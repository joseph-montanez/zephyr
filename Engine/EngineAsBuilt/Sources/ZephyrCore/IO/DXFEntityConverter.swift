import Foundation

/// Converts DXF entity types into Zephyr CADPrimitive arrays.
public enum DXFEntityConverter {

    private static let simplifyLock = NSLock()
    nonisolated(unsafe) private static var _simplifyPolylines: Bool = false
    /// Read on the import path (hot per-polyline) and written from the UI.
    /// Locked so a background import never races a UI toggle; the toggle takes
    /// effect on the next polyline rather than tearing.
    public static var simplifyPolylines: Bool {
        get { simplifyLock.withLock { _simplifyPolylines } }
        set { simplifyLock.withLock { _simplifyPolylines = newValue } }
    }

    /// Convert a DXFEntity to CADPrimitives
    internal static func convertEntityToPrimitives(
        _ e: DXFEntity,
        arrowSize: Double = 1.0,
        bylayerColor: ColorRGBA? = nil,
        showAttributeDefinitionTagWhenEmpty: Bool = false
    ) -> [CADPrimitive] {
        let explicitColor: ColorRGBA? = resolveEntityColor(e)
        let primColor: ColorRGBA? = explicitColor ?? (e.color == 256 ? bylayerColor : nil)

        switch e.eType {
        case .pOINT:
            guard let p = e as? DXFPointEntity else { return [] }
            return [.point(position: cadPoint(p.basePoint, extrusion: p.haveExtrusion ? p.extrusion : nil), color: primColor)]
        case .lINE:
            guard let l = e as? DXFLineEntity else { return [] }
            return [.line(start: yflip(l.basePoint), end: yflip(l.secPoint), color: primColor)]
        case .cIRCLE:
            guard let c = e as? DXFCircleEntity else { return [] }
            return [.circle(center: cadPoint(c.basePoint, extrusion: c.haveExtrusion ? c.extrusion : nil), radius: c.radius, color: primColor)]
        case .aRC:
            guard let a = e as? DXFArcEntity else { return [] }
            let center = cadPoint(a.basePoint, extrusion: a.haveExtrusion ? a.extrusion : nil)
            let angles = arcPrimitiveAngles(a)
            return [.arc(center: center, radius: a.radius,
                        startAngle: angles.start, endAngle: angles.end, color: primColor)]
        case .lWPOLYLINE, .pOLYLINE:
            return convertPolyline(e, color: primColor)
        case .mLINE:
            return convertMline(e, color: primColor)
        case .rEGION:
            return convertRegion(e, color: primColor)
        case .eLLIPSE:
            return convertEllipse(e, color: primColor)
        case .sPLINE:
            return convertSpline(e, color: primColor)
        case .tEXT, .mTEXT, .aTTDEF, .aTTRIB:
            return convertText(
                e,
                color: primColor,
                showAttributeDefinitionTagWhenEmpty: showAttributeDefinitionTagWhenEmpty)
        case .iNSERT:
            return []
        case .sOLID:
            guard let s = e as? DXFSolidEntity else { return [] }
            let ext = s.haveExtrusion ? s.extrusion : nil
            return [.fillPolygon(points: [cadPoint(s.basePoint, extrusion: ext), cadPoint(s.secPoint, extrusion: ext),
                                         cadPoint(s.thirdPoint, extrusion: ext), cadPoint(s.fourPoint, extrusion: ext)], color: primColor)]
        case .e3DFACE:
            guard let f = e as? DXF3DFaceEntity else { return [] }
            let ext = f.haveExtrusion ? f.extrusion : nil
            return [.polygon(points: [cadPoint(f.basePoint, extrusion: ext), cadPoint(f.secPoint, extrusion: ext),
                                     cadPoint(f.thirdPoint, extrusion: ext), cadPoint(f.fourPoint, extrusion: ext)], color: primColor)]
        case .hATCH:
            return convertHatch(e, color: primColor)
        case .dIMENSION:
            guard let d = e as? DXFDimensionEntity else { return [] }
            let def = yflip(d.defPoint); let txt = yflip(d.textPoint)
            return def != txt ? [.line(start: def, end: txt, color: primColor)] : [.point(position: def, color: primColor)]
        case .lEADER:
            return convertLeader(e, arrowSize: arrowSize, color: primColor)
        case .mLEADER:
            return convertMLeader(e, color: primColor)
        case .iMAGE:
            return convertImage(e, color: primColor)
        case .pDFUNDERLAY:
            return convertUnderlay(e)
        case .dWFUNDERLAY, .dGNUNDERLAY:
            return []  // unsupported underlay kinds (no renderer)
        case .xLINE:
            guard let x = e as? DXFXLineEntity else { return [] }
            let base = yflip(x.basePoint); let dir = yflip(x.secPoint)
            return [.xline(point: base, direction: dir, color: primColor)]
        case .rAY:
            guard let r = e as? DXFRayEntity else { return [] }
            return [.ray(start: yflip(r.basePoint), direction: yflip(r.secPoint), color: primColor)]
        case .tRACE:
            guard let t = e as? DXFTraceEntity else { return [] }
            return [.line(start: yflip(t.basePoint), end: yflip(t.secPoint), color: primColor)]
        case .tABLE:
            guard let table = e as? DXFTableEntity,
                  !table.data.columns.isEmpty,
                  !table.data.rows.isEmpty else { return [] }
            return [.table(
                data: table.data,
                origin: yflip(table.insertion),
                color: primColor)]
        case .vIEWPORT, .bLOCK, .uNKNOWN:
            return []
        default:
            return []
        }
    }

    // MARK: - Multiline (MLINE)

    private static func convertMline(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        guard let mline = e as? DXFMlineEntity, mline.vertices.count >= 2 else { return [] }

        let vertexCount = mline.vertices.count
        let styleElements = mline.resolvedStyle?.elements ?? []
        let maxVertexElements = mline.vertices.map(\.elements.count).max() ?? 0
        let elementCount = max(mline.elementCount, max(styleElements.count, maxVertexElements))
        guard elementCount > 0 else { return [] }

        let rawStyleOffsets: [Double] = {
            if !styleElements.isEmpty {
                var offsets = styleElements.map(\.offset)
                while offsets.count < elementCount { offsets.append(0) }
                return offsets
            }
            if elementCount == 2 { return [0.5, -0.5] }
            return Array(repeating: 0.0, count: elementCount)
        }()

        let justificationShift: Double = {
            switch mline.justification {
            case 0: return -(rawStyleOffsets.max() ?? 0) // Top
            case 2: return -(rawStyleOffsets.min() ?? 0) // Bottom
            default: return 0                             // Zero
            }
        }()

        let fallbackOffsets = rawStyleOffsets.map { ($0 + justificationShift) * mline.scale }
        let isClosed = (mline.flags & 2) != 0

        func segmentDirection(at index: Int) -> Vector3 {
            let dir = mline.vertices[index].direction
            if dir.magnitudeSquared > 1e-18 {
                return dir.normalized
            }
            let nextIndex = isClosed
                ? (index + 1) % vertexCount
                : min(index + 1, vertexCount - 1)
            let prevIndex = isClosed
                ? (index - 1 + vertexCount) % vertexCount
                : max(index - 1, 0)
            let delta = nextIndex != index
                ? (mline.vertices[nextIndex].position - mline.vertices[index].position)
                : (mline.vertices[index].position - mline.vertices[prevIndex].position)
            return delta.magnitudeSquared > 1e-18 ? delta.normalized : Vector3(x: 1, y: 0, z: 0)
        }

        var elementPoints: [[Vector3]] = Array(
            repeating: Array(repeating: .zero, count: elementCount),
            count: vertexCount)
        var elementOffsets: [[Double]] = Array(
            repeating: Array(repeating: 0, count: elementCount),
            count: vertexCount)

        for i in 0..<vertexCount {
            let vertex = mline.vertices[i]
            let miter: Vector3 = {
                if vertex.miter.magnitudeSquared > 1e-18 {
                    return vertex.miter.normalized
                }
                let dir = segmentDirection(at: i)
                return Vector3(x: -dir.y, y: dir.x, z: 0).normalized
            }()

            for k in 0..<elementCount {
                let offset: Double
                if k < vertex.elements.count, let firstParam = vertex.elements[k].params.first {
                    offset = firstParam
                } else {
                    offset = fallbackOffsets[k]
                }
                elementOffsets[i][k] = offset
                elementPoints[i][k] = vertex.position + miter * offset
            }
        }

        func sortedElementIndices(at vertexIndex: Int) -> [Int] {
            (0..<elementCount).sorted { elementOffsets[vertexIndex][$0] < elementOffsets[vertexIndex][$1] }
        }

        let segmentCount = isClosed ? vertexCount : (vertexCount - 1)
        let styleFlags = mline.resolvedStyle?.flags ?? 0
        var primitives: [CADPrimitive] = []
        primitives.reserveCapacity(segmentCount * elementCount + 4)

        // 1. Background fill (MLINESTYLE flag bit 1)
        if (styleFlags & 1) != 0, elementCount >= 2 {
            let fillColor: ColorRGBA? = {
                guard let style = mline.resolvedStyle,
                      style.fillColor > 0 && style.fillColor < 256 else {
                    return color
                }
                return DXFColorTable.aciToRGBA(style.fillColor, color24: -1)
            }()
            for s in 0..<segmentCount {
                let i = s
                let j = (s + 1) % vertexCount
                let sortedI = sortedElementIndices(at: i)
                let sortedJ = sortedElementIndices(at: j)
                guard let minI = sortedI.first, let maxI = sortedI.last,
                      let minJ = sortedJ.first, let maxJ = sortedJ.last else { continue }
                primitives.append(.fillPolygon(
                    points: [
                        yflip(elementPoints[i][minI]),
                        yflip(elementPoints[j][minJ]),
                        yflip(elementPoints[j][maxJ]),
                        yflip(elementPoints[i][maxI])
                    ],
                    color: fillColor))
            }
        }

        // 2. Parallel element segments (with optional break/gap parameters)
        for k in 0..<elementCount {
            let elementColor: ColorRGBA? = {
                guard k < styleElements.count else { return color }
                let aci = styleElements[k].color
                if aci > 0 && aci < 256 {
                    return DXFColorTable.aciToRGBA(aci, color24: -1)
                }
                return color
            }()

            for s in 0..<segmentCount {
                let i = s
                let j = (s + 1) % vertexCount
                let pStart = elementPoints[i][k]
                let pEnd = elementPoints[j][k]
                let params = k < mline.vertices[i].elements.count
                    ? mline.vertices[i].elements[k].params
                    : []

                if params.count <= 1 || (params.count == 2 && abs(params[1]) <= 1e-6) {
                    if (pEnd - pStart).magnitudeSquared > 1e-18 {
                        primitives.append(.line(start: yflip(pStart), end: yflip(pEnd), color: elementColor))
                    }
                } else {
                    let segDir = segmentDirection(at: i)
                    let breaks = Array(params.dropFirst())
                    for bIndex in stride(from: 0, to: breaks.count, by: 2) {
                        let subStart = pStart + segDir * breaks[bIndex]
                        let subEnd = (bIndex + 1 < breaks.count)
                            ? (pStart + segDir * breaks[bIndex + 1])
                            : pEnd
                        if (subEnd - subStart).magnitudeSquared > 1e-18 {
                            primitives.append(.line(start: yflip(subStart), end: yflip(subEnd), color: elementColor))
                        }
                    }
                }
            }
        }

        // 3. Miters and end caps
        if elementCount >= 2 {
            func appendCapArc(p1DXF: Vector3, p2DXF: Vector3, outwardDXF: Vector3) {
                let p1 = yflip(p1DXF)
                let p2 = yflip(p2DXF)
                let chord = p2 - p1
                let radius = chord.magnitude * 0.5
                guard radius > 1e-9 else { return }
                let center = (p1 + p2) * 0.5
                let outDir = yflip(outwardDXF).normalized
                let a1 = atan2(p1.y - center.y, p1.x - center.x)
                let a2 = atan2(p2.y - center.y, p2.x - center.x)
                let midCCW = a1 + .pi * 0.5
                let dot = cos(midCCW) * outDir.x + sin(midCCW) * outDir.y
                if dot >= 0 {
                    primitives.append(.arc(center: center, radius: radius, startAngle: a1, endAngle: a2, color: color))
                } else {
                    primitives.append(.arc(center: center, radius: radius, startAngle: a2, endAngle: a1, color: color))
                }
            }

            // Inner vertex miters (flag bit 2)
            if (styleFlags & 2) != 0 {
                let miterRange = isClosed ? (0..<vertexCount) : (1..<(vertexCount - 1))
                for i in miterRange {
                    let sorted = sortedElementIndices(at: i)
                    guard let kMin = sorted.first, let kMax = sorted.last else { continue }
                    let pMin = elementPoints[i][kMin]
                    let pMax = elementPoints[i][kMax]
                    if (pMax - pMin).magnitudeSquared > 1e-18 {
                        primitives.append(.line(start: yflip(pMin), end: yflip(pMax), color: color))
                    }
                }
            }

            // Start caps (when open and not suppressed by MLINE flag bit 4)
            if !isClosed && (mline.flags & 4) == 0 {
                let sorted0 = sortedElementIndices(at: 0)
                if let kMin = sorted0.first, let kMax = sorted0.last {
                    let pMin = elementPoints[0][kMin]
                    let pMax = elementPoints[0][kMax]
                    let outDir = segmentDirection(at: 0) * -1
                    if (styleFlags & 16) != 0, (pMax - pMin).magnitudeSquared > 1e-18 {
                        primitives.append(.line(start: yflip(pMin), end: yflip(pMax), color: color))
                    }
                    if (styleFlags & 64) != 0 {
                        appendCapArc(p1DXF: pMin, p2DXF: pMax, outwardDXF: outDir)
                    }
                    if (styleFlags & 32) != 0 && sorted0.count >= 4 {
                        for m in 1..<(sorted0.count / 2) {
                            appendCapArc(
                                p1DXF: elementPoints[0][sorted0[m]],
                                p2DXF: elementPoints[0][sorted0[sorted0.count - 1 - m]],
                                outwardDXF: outDir)
                        }
                    }
                }
            }

            // End caps (when open and not suppressed by MLINE flag bit 8)
            if !isClosed && (mline.flags & 8) == 0 {
                let lastIdx = vertexCount - 1
                let sortedLast = sortedElementIndices(at: lastIdx)
                if let kMin = sortedLast.first, let kMax = sortedLast.last {
                    let pMin = elementPoints[lastIdx][kMin]
                    let pMax = elementPoints[lastIdx][kMax]
                    let outDir = segmentDirection(at: max(0, lastIdx - 1))
                    if (styleFlags & 256) != 0, (pMax - pMin).magnitudeSquared > 1e-18 {
                        primitives.append(.line(start: yflip(pMin), end: yflip(pMax), color: color))
                    }
                    if (styleFlags & 1024) != 0 {
                        appendCapArc(p1DXF: pMin, p2DXF: pMax, outwardDXF: outDir)
                    }
                    if (styleFlags & 512) != 0 && sortedLast.count >= 4 {
                        for m in 1..<(sortedLast.count / 2) {
                            appendCapArc(
                                p1DXF: elementPoints[lastIdx][sortedLast[m]],
                                p2DXF: elementPoints[lastIdx][sortedLast[sortedLast.count - 1 - m]],
                                outwardDXF: outDir)
                        }
                    }
                }
            }
        }

        return primitives
    }

    // MARK: - Region

    private static func convertRegion(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        guard let region = e as? DXFRegionEntity else { return [] }
        return region.boundaryLoops.flatMap { loop in
            loop.flatMap { boundary in
                convertEntityToPrimitives(boundary, bylayerColor: color)
            }
        }
    }

    // MARK: - Polyline

    private static func convertPolyline(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        if let lw = e as? DXFLWPolylineEntity {
            guard !lw.vertices.isEmpty else { return [] }
            if lw.vertices.count == 1 {
                return [.point(position: cadLWPoint(lw.vertices[0], in: lw), color: color)]
            }
            let isClosed = (lw.flags & 0x01) != 0
            let mirrored = !isDefaultExtrusion(lw.extPoint) && lw.extPoint.z < 0
            let path = CADPolyline(
                vertices: lw.vertices.map { v in
                    var bulge = -v.bulge
                    if mirrored { bulge = -bulge }
                    return CADPolylineVertex(position: cadLWPoint(v, in: lw),
                                             bulge: bulge, startWidth: v.startWidth, endWidth: v.endWidth)
                }, isClosed: isClosed, lineTypeGenerationEnabled: (lw.flags & 0x80) != 0)
            return [.polyline(path: simplifyIfNeeded(path), color: color)]
        }
        if let pl = e as? DXFPolylineEntity {
            guard !pl.vertices.isEmpty else { return [] }
            let mirrored = pl.haveExtrusion && pl.extrusion.z < 0
            let path = CADPolyline(
                vertices: pl.vertices.map { v in
                    var bulge = -v.bulge
                    if mirrored { bulge = -bulge }
                    // Vertex flags: 1 = curve-fit generated, 2 = tangent
                    // defined (group 50), 8 = spline-fit generated,
                    // 16 = spline control point (frame).
                    let kind: CADPolylineVertexKind
                    if (v.flags & 16) != 0 {
                        kind = .splineFrame
                    } else if (v.flags & 8) != 0 {
                        kind = .splineGenerated
                    } else if (v.flags & 1) != 0 {
                        kind = .curveFitGenerated
                    } else {
                        kind = .normal
                    }
                    // DXF group 50 stores degrees in file (y-up) orientation;
                    // parseVertex already converted to radians, so only the
                    // y-flip negation remains to reach internal convention
                    // (matching arc start/end angles).
                    let tangent: Double? = (v.flags & 2) != 0 ? -v.tangentDir : nil
                    return CADPolylineVertex(position: cadPolylinePoint(v, in: pl),
                                             bulge: bulge, startWidth: v.startWidth, endWidth: v.endWidth,
                                             kind: kind, tangent: tangent)
                },
                isClosed: (pl.flags & 0x01) != 0,
                lineTypeGenerationEnabled: (pl.flags & 0x80) != 0,
                curveType: Self.legacyCurveType(flags: pl.flags, group75: pl.curveType))
            return [.polyline(path: simplifyIfNeeded(path), color: color)]
        }
        return []
    }

    /// Maps legacy-POLYLINE smoothing state to the model. Group-70 value 2
    /// (bit 1) = curve-fit vertices added, value 4 (bit 2) = spline-fit
    /// vertices added; group 75 selects the spline degree (5 = quadratic,
    /// 6 = cubic, defaulting to cubic).
    internal static func legacyCurveType(flags: Int, group75: Int) -> CADPolylineCurveType {
        if (flags & 2) != 0 { return .fit }
        if (flags & 4) != 0 {
            return group75 == 5 ? .splineQuadratic : .splineCubic
        }
        return .none
    }

    // MARK: - Ellipse

    private static func convertEllipse(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        guard let el = e as? DXFEllipseEntity else { return [] }
        let normalized = normalizedEllipse(el)
        if normalized.isFull {
            let majorAxis = Vector3(
                x: normalized.major.x,
                y: -normalized.major.y,
                z: normalized.major.z)
            guard majorAxis.magnitude > 1e-12,
                  normalized.ratio > 1e-12 else {
                return [.point(position: yflip(el.basePoint), color: color)]
            }
            return [.ellipse(
                center: yflip(el.basePoint),
                majorAxis: majorAxis,
                minorRatio: normalized.ratio,
                color: color)]
        }

        guard let spline = ellipseArcSpline(el, normalized: normalized, color: color) else {
            return [.point(position: yflip(el.basePoint), color: color)]
        }
        return [spline]
    }


    private static func ellipseArcSpline(
        _ ellipse: DXFEllipseEntity,
        normalized: (major: Vector3, ratio: Double, start: Double, end: Double, isFull: Bool),
        color: ColorRGBA?
    ) -> CADPrimitive? {
        let center = yflip(ellipse.basePoint)
        let major = normalized.major
        let majorLength = major.magnitude
        guard majorLength > 1e-12, normalized.ratio > 1e-12 else { return nil }

        let axisA = Vector3(x: major.x, y: -major.y, z: major.z)
        let axisB = Vector3(
            x: -major.y * normalized.ratio,
            y: -major.x * normalized.ratio,
            z: 0)
        // Exact-zero span is a degenerate arc (point), not a full ellipse;
        // normalizedHatchArcSweep's full-circle promotion is for hatch
        // boundary edges and must not apply here.
        guard abs(normalized.end - normalized.start) > 1e-12 else { return nil }
        let sweep = normalizedHatchArcSweep(
            start: normalized.start,
            end: normalized.end,
            isCCW: true)
        guard sweep > 1e-12 else { return nil }

        let segmentCount = max(1, Int(ceil(sweep / (.pi / 2.0))))
        let step = sweep / Double(segmentCount)
        var controlPoints: [Vector3] = []
        var weights: [Double] = []
        controlPoints.reserveCapacity(segmentCount * 2 + 1)
        weights.reserveCapacity(segmentCount * 2 + 1)

        func point(_ angle: Double, scale: Double = 1.0) -> Vector3 {
            center
                + axisA * (cos(angle) * scale)
                + axisB * (sin(angle) * scale)
        }

        controlPoints.append(point(normalized.start))
        weights.append(1.0)
        for index in 0..<segmentCount {
            let start = normalized.start + Double(index) * step
            let end = start + step
            let half = (end - start) * 0.5
            let weight = cos(half)
            guard weight > 1e-12 else { return nil }
            controlPoints.append(point((start + end) * 0.5, scale: 1.0 / weight))
            weights.append(weight)
            controlPoints.append(point(end))
            weights.append(1.0)
        }

        var knots = [0.0, 0.0, 0.0]
        if segmentCount > 1 {
            for index in 1..<segmentCount {
                knots.append(Double(index))
                knots.append(Double(index))
            }
        }
        knots.append(contentsOf: [Double(segmentCount), Double(segmentCount), Double(segmentCount)])

        return .spline(
            controlPoints: controlPoints,
            knots: knots,
            degree: 2,
            weights: weights,
            color: color)
    }

    // MARK: - Spline

    private static func convertSpline(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        guard let sp = e as? DXFSplineEntity else { return [] }
        let degree = sp.degree > 0 ? sp.degree : 3
        if sp.nControl > 0, sp.nKnots > 0 {
            let cps = sp.controlPoints.map { yflip($0) }
            let weights = sp.weights.isEmpty ? Array(repeating: 1.0, count: cps.count) : sp.weights
            return [.spline(controlPoints: cps, knots: sp.knots, degree: degree,
                           weights: weights.contains { abs($0 - 1.0) > 1e-9 } ? weights : nil, color: color)]
        }
        if sp.nFit > 0 {
            let fpts = sp.fitPoints.map { yflip($0) }
            guard fpts.count > 1 else { return [] }
            return (0..<(fpts.count - 1)).map { .line(start: fpts[$0], end: fpts[$0 + 1], color: color) }
        }
        return []
    }

    // MARK: - Text

    private static func convertText(
        _ e: DXFEntity,
        color: ColorRGBA?,
        showAttributeDefinitionTagWhenEmpty: Bool
    ) -> [CADPrimitive] {
        guard let tx = e as? DXFTextEntity else { return [] }
        let sourceText: String
        if showAttributeDefinitionTagWhenEmpty,
           e.eType == .aTTDEF,
           !tx.attributeTag.isEmpty {
            sourceText = tx.attributeTag
        } else {
            sourceText = tx.text
        }
        let cleaned = cleanTextFormatting(sourceText, entityType: e.eType)
        guard !cleaned.isEmpty else { return [] }
        let height = tx.height > 0 ? tx.height : 2.5
        let isText = e.eType == .tEXT || e.eType == .aTTDEF || e.eType == .aTTRIB
        let isMText = e.eType == .mTEXT
        let useSec = isText && (tx.alignH != 0 || tx.alignV != 0)
        let ref = useSec ? tx.secPoint : tx.basePoint
        var pos = yflip(ref)
        var angle = -tx.angle_p * .pi / 180.0

        // Fit/Aligned: origin is the FIRST definition point; the span to
        // the second point rides xdata (dxf.textFitWidth) and renderers
        // scale the string to land exactly on it.
        if isText && (tx.alignH == 3 || tx.alignH == 5) {
            let start = yflip(tx.basePoint)
            let end = yflip(tx.secPoint)
            let dx = end.x - start.x
            let dy = end.y - start.y
            if abs(dx) > 1e-12 || abs(dy) > 1e-12 {
                pos = Vector3(
                    x: start.x,
                    y: start.y,
                    z: start.z)
                angle = atan2(dy, dx)
            }
        }

        if isText, abs(tx.extrusion.x) < 0.015625, abs(tx.extrusion.y) < 0.015625, tx.extrusion.z < 0 {
            pos = Vector3(x: -pos.x, y: pos.y, z: pos.z)
            angle = tx.angle_p * .pi / 180.0 - .pi
        }

        var alignH = tx.alignH
        var alignV = tx.alignV
        if isMText {
            switch tx.textGen {
            case 1, 4, 7: alignH = 0
            case 2, 5, 8: alignH = 1
            case 3, 6, 9: alignH = 2
            default: alignH = 0
            }

            switch tx.textGen {
            case 1...3: alignV = 3
            case 4...6: alignV = 2
            case 7...9: alignV = 1
            default: alignV = 3
            }
        }

        return [.text(position: pos, text: cleaned, height: height, rotation: angle,
                      style: tx.style, alignH: alignH, alignV: alignV,
                      mtextWidth: isMText && tx.widthScale > 0 ? tx.widthScale : nil, color: color)]
    }

    // MARK: - Hatch

    private static func convertHatch(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        guard let h = e as? DXFHatchEntity else { return [] }
        let boundaryTransform = hatchBoundaryTransform(for: h)
        let (pathRegions, didSubtractTextbox) = extractHatchPathRegionsWithTextboxHoles(
            from: h,
            storedBoundaryTransform: boundaryTransform)
        guard !pathRegions.isEmpty else { return [] }

        let basePattern = h.name.isEmpty ? "SOLID" : h.name
        let scale = h.scale > 0 ? h.scale : 1.0
        let angle = transformedPlanarAngle(
            h.angle_p * .pi / 180.0,
            by: boundaryTransform)
        let pattern = hatchPatternName(
            for: h,
            fallback: basePattern,
            boundaryTransform: boundaryTransform,
            hatchAngle: angle)

        let allLoopPaths = extractAllHatchLoopPaths(
            from: h,
            storedBoundaryTransform: boundaryTransform)

        if h.isGradient == 1 {
            let colors = resolvedGradientColors(for: h, fallback: color ?? .white)
            let gradientName = h.gradientName.isEmpty ? "LINEAR" : h.gradientName
            var primitives = pathRegions.map { region -> CADPrimitive in
                let loops = tessellatedRegion(region)
                return .gradient(
                    outer: loops.outer,
                    holes: loops.holes,
                    gradientName: gradientName,
                    angle: transformedPlanarAngle(
                        h.gradientAngle * .pi / 180.0,
                        by: boundaryTransform),
                    color1: colors.0,
                    color2: colors.1)
            }
            primitives.append(contentsOf: hatchBoundaryCarriers(paths: allLoopPaths))
            return primitives
        }

        if h.solid == 1 {
            var primitives = pathRegions.map { region -> CADPrimitive in
                let loops = tessellatedRegion(region)
                return .fillComplexPolygon(outer: loops.outer, holes: loops.holes, color: color)
            }
            primitives.append(contentsOf: hatchBoundaryCarriers(paths: allLoopPaths))
            return primitives
        }

        let background = h.bgColor >= 0 ? DXFColorTable.aciToRGBA(h.bgColor, color24: -1) : nil
        var primitives: [CADPrimitive] = pathRegions.map { region in
            .hatchPath(boundary: region.outer, holes: region.holes, pattern: pattern,
                       scale: scale, angle: angle,
                       color: color, backgroundColor: background)
        }
        if h.hStyle != 0 || didSubtractTextbox {
            primitives.append(contentsOf: hatchBoundaryCarriers(paths: allLoopPaths))
        }
        return primitives
    }

    internal static func hatchXData(from entity: DXFEntity) -> [String: XDataValue] {
        guard let hatch = entity as? DXFHatchEntity else { return [:] }
        var values: [String: XDataValue] = [
            "dxf.hatchPatternName": .string(hatch.name.isEmpty ? "SOLID" : hatch.name),
            "dxf.hatchScale": .double(hatch.scale),
            "dxf.hatchAngle": .double(hatch.angle_p * .pi / 180.0),
            "dxf.hatchStyle": .int(hatch.hStyle),
            "dxf.hatchPatternDefinitionType": .int(hatch.hPattern),
            "dxf.hatchDouble": .bool(hatch.doubleFlag != 0),
            "dxf.hatchAssociative": .bool(hatch.associative != 0),
            "dxf.hatchIsGradient": .bool(hatch.isGradient != 0),
            "dxf.hatchNonDefaultOCS": .bool(
                hatchBoundaryTransform(for: hatch) != .identity)
        ]

        if hatch.bgColor >= 0 {
            let bg = DXFColorTable.aciToRGBA(hatch.bgColor, color24: -1)
            let hex = String(format: "#%02X%02X%02X%02X", bg.r, bg.g, bg.b, bg.a)
            values["zephyr.hatchBackgroundColor"] = .string(hex)
        }

        if hatch.pixelSize.isFinite, hatch.pixelSize > 0 {
            values["dxf.hatchPixelSize"] = .double(hatch.pixelSize)
        }
        if hatch.handle != 0 {
            values["dxf.hatchRawHandle"] = .int(Int(hatch.handle))
        }
        if !hatch.rawBodyGroups.isEmpty,
           let data = try? JSONEncoder().encode(hatch.rawBodyGroups),
           let json = String(data: data, encoding: .utf8) {
            values["dxf.hatchRawBody"] = .string(json)
        }

        if !hatch.seedPoints.isEmpty {
            let boundaryTransform = hatchBoundaryTransform(for: hatch)
            let points: [[String: Double]] = hatch.seedPoints.map {
                let point = boundaryTransform.transformPoint(yflip($0))
                return ["x": point.x, "y": point.y, "z": point.z]
            }
            if let data = try? JSONSerialization.data(withJSONObject: points),
               let json = String(data: data, encoding: .utf8) {
                values["dxf.hatchSeedPoints"] = .string(json)
            }
        }

        if !hatch.patternLines.isEmpty {
            let lines: [[String: Any]] = hatch.patternLines.map {
                [
                    "angle": $0.angle,
                    "baseX": $0.base.x,
                    "baseY": $0.base.y,
                    "offsetX": $0.offset.x,
                    "offsetY": $0.offset.y,
                    "dashes": $0.dashes
                ]
            }
            if let data = try? JSONSerialization.data(withJSONObject: lines),
               let json = String(data: data, encoding: .utf8) {
                values["dxf.hatchPatternLines"] = .string(json)
            }
        }

        guard hatch.isGradient != 0 else { return values }

        values["dxf.hatchGradientName"] = .string(hatch.gradientName.isEmpty ? "LINEAR" : hatch.gradientName)
        values["dxf.hatchGradientAngle"] = .double(hatch.gradientAngle * .pi / 180.0)
        values["dxf.hatchGradientShift"] = .double(hatch.gradientShift)
        values["dxf.hatchGradientTint"] = .double(hatch.gradientTint)
        values["dxf.hatchGradientSingleColor"] = .bool(hatch.singleColorGrad != 0)

        let stops: [[String: Any]] = hatch.gradientColors.map {
            ["position": $0.position, "aci": Int($0.aci), "rgb": Int($0.rgb)]
        }
        if let data = try? JSONSerialization.data(withJSONObject: stops),
           let json = String(data: data, encoding: .utf8) {
            values["dxf.hatchGradientStops"] = .string(json)
        }
        return values
    }

    private static func resolvedGradientColors(
        for hatch: DXFHatchEntity,
        fallback: ColorRGBA
    ) -> (ColorRGBA, ColorRGBA) {
        let sorted = hatch.gradientColors.sorted { $0.position < $1.position }

        func color(for stop: (position: Double, aci: UInt16, rgb: Int32)?) -> ColorRGBA? {
            guard let stop else { return nil }
            if stop.rgb >= 0 { return rgbToRGBA(stop.rgb) }
            if stop.aci > 0 { return DXFColorTable.aciToRGBA(Int32(stop.aci), color24: -1) }
            return nil
        }

        let first = color(for: sorted.first) ?? fallback
        if hatch.singleColorGrad != 0 {
            let tint = max(0.0, min(1.0, hatch.gradientTint))
            let second = ColorRGBA(
                r: UInt8(max(0, min(255, Int(round(Double(first.r) + (255.0 - Double(first.r)) * tint))))),
                g: UInt8(max(0, min(255, Int(round(Double(first.g) + (255.0 - Double(first.g)) * tint))))),
                b: UInt8(max(0, min(255, Int(round(Double(first.b) + (255.0 - Double(first.b)) * tint))))),
                a: first.a)
            return (first, second)
        }

        let second = color(for: sorted.last) ?? ColorRGBA(
            r: UInt8(min(255, Int(first.r) + 60)),
            g: UInt8(min(255, Int(first.g) + 60)),
            b: UInt8(min(255, Int(first.b) + 60)),
            a: first.a)
        return (first, second)
    }

    private static func hatchPatternName(
        for h: DXFHatchEntity,
        fallback: String,
        boundaryTransform: Transform3D,
        hatchAngle: Double
    ) -> String {
        guard h.solid == 0 else { return fallback }
        return hatchPatternName(
            fallback: fallback,
            patternLines: h.patternLines,
            hatchScale: h.scale,
            boundaryTransform: boundaryTransform,
            hatchAngle: hatchAngle)
    }

    /// Normalize serialized pattern definition lines (file coordinates,
    /// hatch angle/scale already applied, line angle in degrees) into
    /// pattern space and register them, returning the registry key.
    /// Shared by the DXF converter and the native DWG builder; with no
    /// definition lines the plain pattern name is returned unchanged.
    internal static func hatchPatternName(
        fallback: String,
        patternLines: [DXFHatchPatternLineData],
        hatchScale: Double,
        boundaryTransform: Transform3D,
        hatchAngle: Double
    ) -> String {
        guard !patternLines.isEmpty else { return fallback }
        let safeScale = max(abs(hatchScale), 1e-9)
        let transformOrigin = boundaryTransform.transformPoint(.zero)

        func transformVector(_ value: Vector3) -> Vector3 {
            boundaryTransform.transformPoint(value) - transformOrigin
        }

        let lines = patternLines.map { line -> DXFHatchPatternLine in
            let sourceAngle = -line.angle * .pi / 180.0
            let sourceDirection = Vector3(
                x: cos(sourceAngle),
                y: sin(sourceAngle),
                z: 0)
            let transformedDirection = transformVector(sourceDirection)
            let cadAngle = transformedDirection.magnitude > 1e-12
                ? atan2(transformedDirection.y, transformedDirection.x)
                : sourceAngle
            let cosA = cos(-cadAngle)
            let sinA = sin(-cadAngle)

            func toLineSpace(_ p: Vector3, isVector: Bool = false) -> Vector3 {
                let source = Vector3(x: p.x, y: -p.y, z: 0)
                let cad = isVector
                    ? transformVector(source)
                    : boundaryTransform.transformPoint(source)
                return Vector3(
                    x: (cad.x * cosA - cad.y * sinA) / safeScale,
                    y: (cad.x * sinA + cad.y * cosA) / safeScale,
                    z: 0)
            }

            var offset = toLineSpace(line.offset, isVector: true)
            if offset.y < 0.0 {
                offset.x = -offset.x
                offset.y = -offset.y
            }

            return DXFHatchPatternLine(
                angleDegrees: (cadAngle - hatchAngle) * 180.0 / .pi,
                base: toLineSpace(line.base),
                offset: offset,
                dashes: line.dashes.map { $0 / safeScale })
        }

        return DXFHatchGenerator.registerImportedPatternDefinition(name: fallback, lines: lines)
    }

    public struct HatchPathRegion: Sendable {
        public var outer: CADPolyline
        public var holes: [CADPolyline]

        public init(outer: CADPolyline, holes: [CADPolyline] = []) {
            self.outer = outer
            self.holes = holes
        }
    }

    private static func tessellatedRegion(_ region: HatchPathRegion) -> (outer: [Vector3], holes: [[Vector3]]) {
        let outer = cleanAdjacentPoints(region.outer.tessellatedPoints())
        let holes = region.holes
            .map { cleanAdjacentPoints($0.tessellatedPoints()) }
            .filter { $0.count >= 3 }
        return (outer, holes)
    }

    private static func hatchBoundaryCarriers(paths: [CADPolyline]) -> [CADPrimitive] {
        var primitives: [CADPrimitive] = []
        for sourcePath in paths {
            var path = sourcePath
            path.isHatchBoundaryCarrier = true
            primitives.append(.polyline(path: path, color: .transparent))
        }
        return primitives
    }

    private static func extractAllHatchLoopPaths(
        from h: DXFHatchEntity,
        storedBoundaryTransform: Transform3D
    ) -> [CADPolyline] {
        h.loops.compactMap { loop in
            guard let path = buildHatchLoopPath(
                loop,
                storedBoundaryTransform: storedBoundaryTransform) else { return nil }
            let points = cleanAdjacentPoints(path.tessellatedPoints())
            guard points.count >= 3 else { return nil }
            return path
        }
    }

    public static func classifyHatchPathRegions(
        paths: [CADPolyline],
        islandStyle: Int,
        requireClosed: Bool = true
    ) -> [HatchPathRegion] {
        classifyHatchPathRegionsWithExclusionStatus(
            paths: paths,
            islandStyle: islandStyle,
            requireClosed: requireClosed
        ).regions
    }

    internal static func classifyHatchPathRegionsWithExclusionStatus(
        paths: [CADPolyline],
        islandStyle: Int,
        requireClosed: Bool = true
    ) -> (regions: [HatchPathRegion], didSubtractTextbox: Bool) {
        guard !paths.isEmpty else { return ([], false) }

        // Group 92 bit 8 marks a textbox loop: an exclusion rectangle
        // around text that the hatch must never paint over. Textbox loops
        // are invisible to island detection; `applyTextboxExclusions`
        // applies them as holes or subtracts straddling/overlapping ones.
        let boundaryPaths = paths.filter { (($0.hatchLoopType ?? 0) & 8) == 0 }
        let textboxPaths = paths.filter { (($0.hatchLoopType ?? 0) & 8) != 0 }

        let candidates: [(path: CADPolyline, points: [Vector3], area: Double, closed: Bool)] = boundaryPaths.compactMap { path in
            let points = cleanAdjacentPoints(path.tessellatedPoints())
            guard points.count >= 3 else { return nil }
            let closed = requireClosed ? hatchLoopIsClosed(path) : true
            return (path: path, points: points, area: abs(signedArea(points)), closed: closed)
        }
        guard !candidates.isEmpty else { return ([], false) }

        var parent = Array<Int?>(repeating: nil, count: candidates.count)
        for child in candidates.indices {
            let probe = interiorProbe(candidates[child].points)
            var bestParent: Int?
            var bestArea = Double.infinity
            for possibleParent in candidates.indices where possibleParent != child {
                guard candidates[possibleParent].area > candidates[child].area + 1e-9 else { continue }
                let polygon = candidates[possibleParent].points
                guard pointStrictlyInPolygon(probe, polygon) else { continue }
                if candidates[possibleParent].area < bestArea {
                    bestArea = candidates[possibleParent].area
                    bestParent = possibleParent
                }
            }
            parent[child] = bestParent
        }

        func depth(of index: Int) -> Int {
            var value = 0
            var cursor = parent[index]
            var visited = Set<Int>()
            while let current = cursor, visited.insert(current).inserted {
                value += 1
                cursor = parent[current]
            }
            return value
        }

        let depths = candidates.indices.map(depth)
        var children: [[Int]] = Array(repeating: [], count: candidates.count)
        for index in candidates.indices {
            if let p = parent[index] { children[p].append(index) }
        }

        // Open boundary loops cannot bound a fill: AutoCAD reports them
        // as errors, and triangulating one paints its implicit closing
        // chord (river hatch 39ED in historical-center-of-krasnoyarsk.dwg
        // spanned the city on a 3824-unit gap). Drop an open loop together
        // with everything nested inside it; an open hole simply stops
        // excluding, so its region paints over it.
        var dropped = Set<Int>()
        for index in candidates.indices {
            var cursor: Int? = index
            var visited = Set<Int>()
            while let current = cursor, visited.insert(current).inserted {
                if !candidates[current].closed {
                    dropped.insert(index)
                    break
                }
                cursor = parent[current]
            }
        }
        guard dropped.count < candidates.count else { return ([], false) }

        let outerIndices: [Int]
        switch islandStyle {
        case 1, 2:
            outerIndices = candidates.indices.filter { depths[$0] == 0 && !dropped.contains($0) }
        default:
            outerIndices = candidates.indices.filter { depths[$0] % 2 == 0 && !dropped.contains($0) }
        }

        let regions = outerIndices
            .sorted { candidates[$0].area > candidates[$1].area }
            .map { outerIndex in
                let holes: [CADPolyline]
                switch islandStyle {
                case 2:
                    holes = []
                default:
                    holes = children[outerIndex]
                        .filter { depths[$0] == depths[outerIndex] + 1 && !dropped.contains($0) }
                        .sorted { candidates[$0].area > candidates[$1].area }
                        .map { candidates[$0].path }
                }
                return HatchPathRegion(outer: candidates[outerIndex].path, holes: holes)
            }

        return applyTextboxExclusions(
            regions: regions,
            textboxPaths: textboxPaths,
            requireClosed: requireClosed)
    }

    /// Regions from `extractHatchPathRegionsWithTextboxHoles` with textbox
    /// loops (group 92 bit 8) punched as holes or boolean-subtracted when
    /// they straddle/touch region boundaries or overlap holes/textboxes.
    private static func extractHatchPathRegionsWithTextboxHoles(
        from h: DXFHatchEntity,
        storedBoundaryTransform: Transform3D
    ) -> (regions: [HatchPathRegion], didSubtractTextbox: Bool) {
        guard !h.loops.isEmpty else { return ([], false) }
        let paths = h.loops.compactMap { loop in
            buildHatchLoopPath(loop, storedBoundaryTransform: storedBoundaryTransform)
        }
        return classifyHatchPathRegionsWithExclusionStatus(
            paths: paths,
            islandStyle: h.hStyle,
            requireClosed: true)
    }

    private static func applyTextboxExclusions(
        regions: [HatchPathRegion],
        textboxPaths: [CADPolyline],
        requireClosed: Bool
    ) -> (regions: [HatchPathRegion], didSubtractTextbox: Bool) {
        guard !regions.isEmpty, !textboxPaths.isEmpty else { return (regions, false) }

        struct TextboxCandidate {
            var path: CADPolyline
            var points: [Vector3]
            var bounds: (minX: Double, minY: Double, maxX: Double, maxY: Double)
        }

        let textboxes: [TextboxCandidate] = textboxPaths.compactMap { path in
            if requireClosed && !hatchLoopIsClosed(path) { return nil }
            let pts = cleanAdjacentPoints(path.tessellatedPoints())
            guard pts.count >= 3 else { return nil }
            return TextboxCandidate(path: path, points: pts, bounds: hatchBounds(pts))
        }
        guard !textboxes.isEmpty else { return (regions, false) }

        var result: [HatchPathRegion] = []
        result.reserveCapacity(regions.count)
        var didSubtractAny = false

        for region in regions {
            let outerPtsRaw = cleanAdjacentPoints(region.outer.tessellatedPoints())
            guard outerPtsRaw.count >= 3 else { continue }

            let regionVerts = region.outer.vertices.map(\.position)
                + region.holes.flatMap { $0.vertices.map(\.position) }
            let regionZMin = regionVerts.map(\.z).min() ?? 0.0
            let regionZMax = regionVerts.map(\.z).max() ?? 0.0
            let isTilted3D = (regionZMax - regionZMin) > RegionBuilder.planarTolerance

            let frame: (origin: Vector3, u: Vector3, v: Vector3, normal: Vector3)? = isTilted3D
                ? planeFrame(for: outerPtsRaw)
                : nil

            func project2D(_ points: [Vector3]) -> [Vector3] {
                guard let frame else { return points }
                return points.map { p in
                    let d = p - frame.origin
                    return Vector3(x: d.dot(frame.u), y: d.dot(frame.v), z: 0.0)
                }
            }

            func projectPolyline2D(_ path: CADPolyline) -> CADPolyline {
                let prepared = preparePolylineForRegionBoolean(path)
                guard let frame else { return prepared }
                var out = prepared
                for idx in out.vertices.indices {
                    let d = out.vertices[idx].position - frame.origin
                    out.vertices[idx].position = Vector3(x: d.dot(frame.u), y: d.dot(frame.v), z: 0.0)
                }
                return out
            }

            let outerPts = project2D(outerPtsRaw)
            let outerBox = hatchBounds(outerPts)
            let holePtsList = region.holes
                .map { project2D(cleanAdjacentPoints($0.tessellatedPoints())) }
                .filter { $0.count >= 3 }

            struct LocalTextbox {
                var sourceIndex: Int
                var path: CADPolyline
                var points: [Vector3]
                var bounds: (minX: Double, minY: Double, maxX: Double, maxY: Double)
            }

            var activeTextboxes: [LocalTextbox] = []
            for (idx, tb) in textboxes.enumerated() {
                if let frame {
                    let maxOffPlane = tb.points.map { abs(($0 - frame.origin).dot(frame.normal)) }.max() ?? 0.0
                    guard maxOffPlane <= RegionBuilder.planarTolerance else { continue }
                    let projPts = project2D(tb.points)
                    let projBox = hatchBounds(projPts)
                    guard boundsOverlap(projBox, outerBox, padding: 1e-6) else { continue }
                    guard !polygonsAreDisjoint2D(projPts, outerPts) else { continue }
                    if holePtsList.contains(where: { polygonStrictlyInside2D(projPts, container: $0) }) {
                        continue
                    }
                    activeTextboxes.append(LocalTextbox(
                        sourceIndex: idx, path: tb.path, points: projPts, bounds: projBox))
                } else {
                    guard boundsOverlap(tb.bounds, outerBox, padding: 1e-6) else { continue }
                    let tbZMin = tb.points.map(\.z).min() ?? 0.0
                    let tbZMax = tb.points.map(\.z).max() ?? 0.0
                    guard max(regionZMax, tbZMax) - min(regionZMin, tbZMin) <= RegionBuilder.planarTolerance else {
                        continue
                    }
                    guard !polygonsAreDisjoint2D(tb.points, outerPts) else { continue }
                    if holePtsList.contains(where: { polygonStrictlyInside2D(tb.points, container: $0) }) {
                        continue
                    }
                    activeTextboxes.append(LocalTextbox(
                        sourceIndex: idx, path: tb.path, points: tb.points, bounds: tb.bounds))
                }
            }

            guard !activeTextboxes.isEmpty else {
                result.append(region)
                continue
            }

            var directHoles: [CADPolyline] = []
            var booleanCutters: [LocalTextbox] = []

            for i in activeTextboxes.indices {
                let tb = activeTextboxes[i]
                let strictlyInOuter = polygonStrictlyInside2D(tb.points, container: outerPts)
                let disjointFromHoles = !holePtsList.contains { !polygonsAreDisjoint2D(tb.points, $0) }
                let disjointFromOtherTextboxes = !activeTextboxes.indices.contains { j in
                    j != i && !polygonsAreDisjoint2D(tb.points, activeTextboxes[j].points)
                }
                if strictlyInOuter && disjointFromHoles && disjointFromOtherTextboxes {
                    directHoles.append(tb.path)
                } else {
                    booleanCutters.append(tb)
                }
            }

            var updatedRegion = region
            updatedRegion.holes.append(contentsOf: directHoles)

            guard !booleanCutters.isEmpty else {
                result.append(updatedRegion)
                continue
            }

            // Translate to local bbox center before invoking RegionBoolean so
            // large world coordinates cannot lose precision or overflow Int64
            // node quantization.
            var combinedBox = outerBox
            for tb in booleanCutters {
                combinedBox.minX = min(combinedBox.minX, tb.bounds.minX)
                combinedBox.minY = min(combinedBox.minY, tb.bounds.minY)
                combinedBox.maxX = max(combinedBox.maxX, tb.bounds.maxX)
                combinedBox.maxY = max(combinedBox.maxY, tb.bounds.maxY)
            }
            let localCenter = Vector3(
                x: (combinedBox.minX + combinedBox.maxX) * 0.5,
                y: (combinedBox.minY + combinedBox.maxY) * 0.5,
                z: 0.0)
            let negCenter = Vector3(x: -localCenter.x, y: -localCenter.y, z: 0.0)

            let targetOuter = translatedPolyline(projectPolyline2D(updatedRegion.outer), by: negCenter)
            let targetHoles = updatedRegion.holes.map {
                translatedPolyline(projectPolyline2D($0), by: negCenter)
            }
            let dummyLayerID = UUID()
            let targetSolid = BooleanSolid(
                outer: targetOuter,
                holes: targetHoles,
                layerID: dummyLayerID)
            let cutterSolids = booleanCutters.map { tb in
                BooleanSolid(
                    outer: translatedPolyline(projectPolyline2D(tb.path), by: negCenter),
                    holes: [],
                    layerID: dummyLayerID)
            }

            let (faces, failures) = RegionBoolean.apply(
                .subtract,
                targets: [targetSolid],
                cutters: cutterSolids)
            if failures.isEmpty {
                didSubtractAny = true
                for face in faces {
                    func restorePolyline(_ path: CADPolyline) -> CADPolyline {
                        var out = translatedPolyline(path, by: localCenter)
                        if let frame {
                            for idx in out.vertices.indices {
                                let p = out.vertices[idx].position
                                out.vertices[idx].position = frame.origin + frame.u * p.x + frame.v * p.y
                            }
                        }
                        return out
                    }
                    result.append(HatchPathRegion(
                        outer: restorePolyline(face.outer),
                        holes: face.holes.map(restorePolyline)))
                }
            } else {
                result.append(updatedRegion)
            }
        }

        return (result, didSubtractAny)
    }

    private static func preparePolylineForRegionBoolean(_ path: CADPolyline) -> CADPolyline {
        let needsTessellation = path.hatchEdges.contains { edge in
            switch edge {
            case .ellipticalArc, .spline: return true
            case .line, .circularArc: return false
            }
        } || (!path.hasBulges && path.vertices.count < 3)
        guard needsTessellation else { return path }
        let points = cleanAdjacentPoints(path.tessellatedPoints())
        return CADPolyline(points: points, isClosed: true)
    }

    private static func translatedPolyline(_ path: CADPolyline, by delta: Vector3) -> CADPolyline {
        var out = path
        for idx in out.vertices.indices {
            let p = out.vertices[idx].position
            out.vertices[idx].position = Vector3(x: p.x + delta.x, y: p.y + delta.y, z: p.z + delta.z)
        }
        return out
    }

    private static func planeFrame(for points: [Vector3]) -> (origin: Vector3, u: Vector3, v: Vector3, normal: Vector3)? {
        guard points.count >= 3 else { return nil }
        let origin = points[0]
        var farthest = Vector3.zero
        var farthestDistSq = 0.0
        for point in points.dropFirst() {
            let d = point - origin
            let dSq = d.magnitudeSquared
            if dSq > farthestDistSq {
                farthestDistSq = dSq
                farthest = d
            }
        }
        guard farthestDistSq > 1e-24 else { return nil }

        var bestCross = Vector3.zero
        var bestCrossSq = 0.0
        for point in points.dropFirst() {
            let c = farthest.cross(point - origin)
            let cSq = c.magnitudeSquared
            if cSq > bestCrossSq {
                bestCrossSq = cSq
                bestCross = c
            }
        }
        guard bestCrossSq > 1e-24 else { return nil }
        let normal = bestCross.normalized
        let u = farthest.normalized
        let v = normal.cross(u).normalized
        return (origin, u, v, normal)
    }

    private static func boundsOverlap(
        _ lhs: (minX: Double, minY: Double, maxX: Double, maxY: Double),
        _ rhs: (minX: Double, minY: Double, maxX: Double, maxY: Double),
        padding: Double = 1e-6
    ) -> Bool {
        lhs.maxX >= rhs.minX - padding && rhs.maxX >= lhs.minX - padding
            && lhs.maxY >= rhs.minY - padding && rhs.maxY >= lhs.minY - padding
    }

    private static func pointSegmentDistanceSquared2D(_ point: Vector3, _ start: Vector3, _ end: Vector3) -> Double {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        if lengthSquared <= 1e-24 {
            let px = point.x - start.x
            let py = point.y - start.y
            return px * px + py * py
        }
        let t = max(0.0, min(1.0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        let projX = start.x + t * dx
        let projY = start.y + t * dy
        let px = point.x - projX
        let py = point.y - projY
        return px * px + py * py
    }

    private static func segmentIntersectsOrTouches2D(
        _ a: Vector3, _ b: Vector3,
        _ c: Vector3, _ d: Vector3,
        tolerance: Double = 1e-9
    ) -> Bool {
        if max(a.x, b.x) < min(c.x, d.x) - tolerance
            || max(c.x, d.x) < min(a.x, b.x) - tolerance
            || max(a.y, b.y) < min(c.y, d.y) - tolerance
            || max(c.y, d.y) < min(a.y, b.y) - tolerance {
            return false
        }
        let tolSq = tolerance * tolerance
        if pointSegmentDistanceSquared2D(a, c, d) <= tolSq
            || pointSegmentDistanceSquared2D(b, c, d) <= tolSq
            || pointSegmentDistanceSquared2D(c, a, b) <= tolSq
            || pointSegmentDistanceSquared2D(d, a, b) <= tolSq {
            return true
        }
        let ux = b.x - a.x, uy = b.y - a.y
        let vx = d.x - c.x, vy = d.y - c.y
        let lu = hypot(ux, uy), lv = hypot(vx, vy)
        guard lu > 1e-12, lv > 1e-12 else { return false }
        let denom = ux * vy - uy * vx
        guard abs(denom) > 1e-12 * lu * lv else { return false }
        let wx = c.x - a.x, wy = c.y - a.y
        let t = (wx * vy - wy * vx) / denom
        let u = (wx * uy - wy * ux) / denom
        return t >= 0.0 && t <= 1.0 && u >= 0.0 && u <= 1.0
    }

    private static func polygonsHaveEdgeIntersection2D(_ lhs: [Vector3], _ rhs: [Vector3]) -> Bool {
        guard lhs.count >= 2, rhs.count >= 2 else { return false }
        let rhsBox = hatchBounds(rhs)
        for i in lhs.indices {
            let a = lhs[i]
            let b = lhs[(i + 1) % lhs.count]
            let edgeMinX = min(a.x, b.x), edgeMaxX = max(a.x, b.x)
            let edgeMinY = min(a.y, b.y), edgeMaxY = max(a.y, b.y)
            guard edgeMaxX >= rhsBox.minX - 1e-6 && rhsBox.maxX >= edgeMinX - 1e-6
                && edgeMaxY >= rhsBox.minY - 1e-6 && rhsBox.maxY >= edgeMinY - 1e-6 else {
                continue
            }
            for j in rhs.indices {
                let c = rhs[j]
                let d = rhs[(j + 1) % rhs.count]
                if segmentIntersectsOrTouches2D(a, b, c, d) {
                    return true
                }
            }
        }
        return false
    }

    private static func polygonsAreDisjoint2D(_ lhs: [Vector3], _ rhs: [Vector3]) -> Bool {
        if polygonsHaveEdgeIntersection2D(lhs, rhs) { return false }
        if pointInPolygon(interiorProbe(lhs), rhs) || lhs.contains(where: { pointInPolygon($0, rhs) }) {
            return false
        }
        if pointInPolygon(interiorProbe(rhs), lhs) || rhs.contains(where: { pointInPolygon($0, lhs) }) {
            return false
        }
        return true
    }

    private static func polygonStrictlyInside2D(_ inner: [Vector3], container: [Vector3]) -> Bool {
        let innerBox = hatchBounds(inner)
        let containerBox = hatchBounds(container)
        guard innerBox.minX >= containerBox.minX - 1e-6
            && innerBox.maxX <= containerBox.maxX + 1e-6
            && innerBox.minY >= containerBox.minY - 1e-6
            && innerBox.maxY <= containerBox.maxY + 1e-6 else {
            return false
        }
        if polygonsHaveEdgeIntersection2D(inner, container) { return false }
        guard pointInPolygon(interiorProbe(inner), container) else { return false }
        return inner.allSatisfy { pointInPolygon($0, container) }
    }

    private static func interiorProbe(_ points: [Vector3]) -> Vector3 {
        guaranteedInteriorProbe(points)
    }

    private static func buildHatchLoopPath(
        _ loop: DXFHatchLoop,
        storedBoundaryTransform: Transform3D
    ) -> CADPolyline? {
        let storedPath = buildHatchPath(from: loop.entities).map {
            var path = storedBoundaryTransform == .identity
                ? $0
                : $0.transformed(by: storedBoundaryTransform)
            path.hatchLoopType = loop.type
            path.hatchSourceBoundaryHandles = loop.sourceBoundaryHandles
            return path
        }
        guard !loop.sourceBoundaryEntities.isEmpty else { return storedPath }

        guard var sourcePath = buildHatchPath(from: loop.sourceBoundaryEntities) else {
            return storedPath
        }
        sourcePath.hatchLoopType = loop.type
        sourcePath.hatchSourceBoundaryHandles = loop.sourceBoundaryHandles
        guard let storedPath else { return sourcePath }

        return hatchPathsAreEquivalent(sourcePath, storedPath) ? sourcePath : storedPath
    }

    private static func buildHatchPath(from entities: [DXFEntity]) -> CADPolyline? {
        var edges: [CADPolyline] = []
        edges.reserveCapacity(entities.count)

        for entity in entities {
            if let path = hatchEdgePath(entity), path.tessellatedPoints().count >= 2 {
                edges.append(path)
            }
        }

        if edges.count == 1 {
            var path = edges[0]
            let tessellated = path.tessellatedPoints()
            let points = cleanAdjacentPoints(tessellated)
            guard points.count >= 3 else { return nil }
            if let first = tessellated.first,
               let last = tessellated.last,
               first.distance(to: last) <= hatchClosureTolerance(for: tessellated) {
                path.isClosed = true
            }
            return path
        }

        return stitchHatchPaths(edges)
    }

    private static func hatchPathsAreEquivalent(_ lhs: CADPolyline, _ rhs: CADPolyline) -> Bool {
        let lhsPoints = cleanAdjacentPoints(lhs.tessellatedPoints(segmentsPerRadian: 12.0))
        let rhsPoints = cleanAdjacentPoints(rhs.tessellatedPoints(segmentsPerRadian: 12.0))
        guard lhsPoints.count >= 3, rhsPoints.count >= 3 else { return false }

        let rhsBounds = hatchBounds(rhsPoints)
        let lhsBounds = hatchBounds(lhsPoints)
        let diagonal = max(hypot(rhsBounds.maxX - rhsBounds.minX, rhsBounds.maxY - rhsBounds.minY), 1e-9)
        let tolerance = max(diagonal * 0.005, 1e-5)

        guard abs(lhsBounds.minX - rhsBounds.minX) <= tolerance,
              abs(lhsBounds.minY - rhsBounds.minY) <= tolerance,
              abs(lhsBounds.maxX - rhsBounds.maxX) <= tolerance,
              abs(lhsBounds.maxY - rhsBounds.maxY) <= tolerance else {
            return false
        }

        let lhsArea = abs(signedArea(lhsPoints))
        let rhsArea = abs(signedArea(rhsPoints))
        let areaTolerance = max(rhsArea * 0.02, diagonal * tolerance * 2.0)
        guard abs(lhsArea - rhsArea) <= areaTolerance else { return false }

        let toleranceSquared = tolerance * tolerance
        return maxDistanceSquared(from: lhsPoints, to: rhsPoints, closed: rhs.isClosed) <= toleranceSquared
            && maxDistanceSquared(from: rhsPoints, to: lhsPoints, closed: lhs.isClosed) <= toleranceSquared
    }

    private static func hatchBounds(_ points: [Vector3]) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        guard let first = points.first else { return (0, 0, 0, 0) }
        var minX = first.x
        var minY = first.y
        var maxX = first.x
        var maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            minY = min(minY, point.y)
            maxX = max(maxX, point.x)
            maxY = max(maxY, point.y)
        }
        return (minX, minY, maxX, maxY)
    }

    private static func maxDistanceSquared(
        from points: [Vector3],
        to path: [Vector3],
        closed: Bool
    ) -> Double {
        guard points.count > 0, path.count > 1 else { return .infinity }
        let segmentCount = closed ? path.count : path.count - 1
        var maximum = 0.0
        for point in points {
            var minimum = Double.infinity
            for index in 0..<segmentCount {
                let next = (index + 1) % path.count
                minimum = min(minimum, pointSegmentDistanceSquared(point, path[index], path[next]))
            }
            maximum = max(maximum, minimum)
        }
        return maximum
    }

    private static func pointSegmentDistanceSquared(_ point: Vector3, _ start: Vector3, _ end: Vector3) -> Double {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dz = end.z - start.z
        let lengthSquared = dx * dx + dy * dy + dz * dz
        if lengthSquared <= 1e-24 {
            let px = point.x - start.x
            let py = point.y - start.y
            let pz = point.z - start.z
            return px * px + py * py + pz * pz
        }
        let projection = ((point.x - start.x) * dx
            + (point.y - start.y) * dy
            + (point.z - start.z) * dz) / lengthSquared
        let t = max(0.0, min(1.0, projection))
        let px = point.x - (start.x + dx * t)
        let py = point.y - (start.y + dy * t)
        let pz = point.z - (start.z + dz * t)
        return px * px + py * py + pz * pz
    }

    private static func hatchEdgePath(_ ent: DXFEntity) -> CADPolyline? {
        if let lw = ent as? DXFLWPolylineEntity {
            return hatchLWPolylinePath(lw)
        }
        if let pl = ent as? DXFPolylineEntity {
            return hatchPolylinePath(pl)
        }
        if let arc = ent as? DXFArcEntity {
            return hatchArcPath(arc)
        }
        if let circle = ent as? DXFCircleEntity {
            return hatchCirclePath(circle)
        }
        if let ellipse = ent as? DXFEllipseEntity {
            return hatchEllipsePath(ellipse)
        }
        if let spline = ent as? DXFSplineEntity {
            return hatchSplinePath(spline)
        }
        if let line = ent as? DXFLineEntity {
            let start = yflip(line.basePoint)
            let end = yflip(line.secPoint)
            return CADPolyline(points: [start, end], hatchEdges: [.line(start: start, end: end)])
        }
        return nil
    }

    private static func hatchLWPolylinePath(_ polyline: DXFLWPolylineEntity) -> CADPolyline? {
        guard !polyline.vertices.isEmpty else { return nil }
        let vertices = polyline.vertices.map {
            var bulge = -$0.bulge
            if !isDefaultExtrusion(polyline.extPoint) && polyline.extPoint.z < 0 { bulge = -bulge }
            return CADPolylineVertex(position: cadLWPoint($0, in: polyline),
                                     bulge: bulge,
                                     startWidth: $0.startWidth,
                                     endWidth: $0.endWidth)
        }
        var path = CADPolyline(vertices: vertices, isClosed: (polyline.flags & 1) != 0)
        path.hatchEdges = analyticEdges(from: path)
        return path
    }

    private static func hatchPolylinePath(_ polyline: DXFPolylineEntity) -> CADPolyline? {
        guard !polyline.vertices.isEmpty else { return nil }
        let vertices = polyline.vertices.map {
            var bulge = -$0.bulge
            if polyline.haveExtrusion && polyline.extrusion.z < 0 { bulge = -bulge }
            return CADPolylineVertex(position: cadPolylinePoint($0, in: polyline),
                                     bulge: bulge,
                                     startWidth: $0.startWidth,
                                     endWidth: $0.endWidth)
        }
        var path = CADPolyline(vertices: vertices, isClosed: (polyline.flags & 1) != 0)
        path.hatchEdges = analyticEdges(from: path)
        return path
    }

    private static func analyticEdges(from path: CADPolyline) -> [CADHatchEdge] {
        guard path.segmentCount > 0 else { return [] }
        return (0..<path.segmentCount).map { segment in
            if let arc = path.arcParameters(forSegment: segment) {
                return .circularArc(center: arc.center, radius: arc.radius,
                                    startAngle: arc.startAngle, sweep: arc.sweep)
            }
            return .line(start: path.vertices[segment].position,
                         end: path.vertices[path.endVertexIndex(forSegment: segment)].position)
        }
    }

    private static func hatchArcPath(_ arc: DXFArcEntity) -> CADPolyline? {
        guard arc.radius > 1e-12 else { return nil }
        let center = yflip(arc.basePoint)
        let parameters = hatchCircularArcParameters(arc)
        let startAngle = parameters.startAngle
        let sweep = parameters.sweep
        guard abs(sweep) > 1e-12 else { return nil }

        let edge = CADHatchEdge.circularArc(
            center: center, radius: arc.radius, startAngle: startAngle, sweep: sweep)
        let start = edge.startPoint!

        if abs(abs(sweep) - .pi * 2.0) < 1e-7 {
            let midAngle = startAngle + sweep * 0.5
            let midpoint = Vector3(x: center.x + arc.radius * cos(midAngle),
                                   y: center.y + arc.radius * sin(midAngle), z: center.z)
            let halfBulge = tan(sweep * 0.125)
            return CADPolyline(
                vertices: [
                    CADPolylineVertex(position: start, bulge: halfBulge),
                    CADPolylineVertex(position: midpoint, bulge: halfBulge)
                ],
                isClosed: true,
                hatchEdges: [edge])
        }

        return CADPolyline(
            vertices: [
                CADPolylineVertex(position: start, bulge: tan(sweep * 0.25)),
                CADPolylineVertex(position: edge.endPoint!)
            ],
            hatchEdges: [edge])
    }

    private static func hatchCirclePath(_ circle: DXFCircleEntity) -> CADPolyline? {
        guard circle.radius > 1e-12 else { return nil }
        let center = yflip(circle.basePoint)
        let edge = CADHatchEdge.circularArc(
            center: center,
            radius: circle.radius,
            startAngle: 0.0,
            sweep: .pi * 2.0)
        let start = Vector3(
            x: center.x + circle.radius,
            y: center.y,
            z: center.z)
        let midpoint = Vector3(
            x: center.x - circle.radius,
            y: center.y,
            z: center.z)
        return CADPolyline(
            vertices: [
                CADPolylineVertex(position: start, bulge: 1.0),
                CADPolylineVertex(position: midpoint, bulge: 1.0)
            ],
            isClosed: true,
            hatchEdges: [edge])
    }

    private static func hatchEllipsePath(_ ellipse: DXFEllipseEntity) -> CADPolyline? {
        let normalized = normalizedEllipse(ellipse)
        let center = yflip(ellipse.basePoint)
        let majorLength = normalized.major.magnitude
        let minorLength = majorLength * normalized.ratio
        guard majorLength > 1e-12, minorLength > 1e-12 else { return nil }

        let rotation = atan2(normalized.major.y, normalized.major.x)
        let axisU = Vector3(x: majorLength * cos(rotation),
                            y: -majorLength * sin(rotation), z: 0)
        let axisV = Vector3(x: -minorLength * sin(rotation),
                            y: -minorLength * cos(rotation), z: 0)

        let dxfIsCCW = ellipse.isCCW != 0
        let startParam = dxfIsCCW ? normalized.start : -normalized.start
        let endParam = dxfIsCCW ? normalized.end : -normalized.end
        let sweep = normalizedHatchArcSweep(
            start: startParam,
            end: endParam,
            isCCW: dxfIsCCW)
        guard abs(sweep) > 1e-12 else { return nil }

        let edge = CADHatchEdge.ellipticalArc(
            center: center, axisU: axisU, axisV: axisV,
            startParam: startParam, sweep: sweep)
        let points = edge.tessellatedPoints(segmentsPerRadian: 4.0)
        guard let first = points.first, let last = points.last else { return nil }
        if normalized.isFull {
            return CADPolyline(points: [first, points[points.count / 2]], isClosed: true, hatchEdges: [edge])
        }
        return CADPolyline(points: [first, last], hatchEdges: [edge])
    }

    private static func hatchSplinePath(_ spline: DXFSplineEntity) -> CADPolyline? {
        let controlPoints: [Vector3]
        if spline.nControl > 0, !spline.controlPoints.isEmpty {
            controlPoints = spline.controlPoints.map { yflip($0) }
        } else if spline.nFit > 0, !spline.fitPoints.isEmpty {
            controlPoints = spline.fitPoints.map { yflip($0) }
        } else {
            return nil
        }

        let degree = spline.degree > 0 ? spline.degree : 3
        let declaredClosed = (spline.flags & 1) != 0
        let periodic = (spline.flags & 2) != 0
        let weights = spline.weights.isEmpty
            ? nil
            : normalizedSplineWeights(spline.weights, controlCount: controlPoints.count)
        let fitPoints = spline.fitPoints.map { yflip($0) }
        let startTangent = spline.fitPoints.isEmpty ? nil : yflipVector(spline.tgStart)
        let endTangent = spline.fitPoints.isEmpty ? nil : yflipVector(spline.tgEnd)
        var edge = CADHatchEdge.spline(CADHatchSplineData(
            controlPoints: controlPoints,
            knots: spline.knots,
            degree: degree,
            weights: weights,
            fitPoints: fitPoints,
            startTangent: startTangent,
            endTangent: endTangent,
            closed: declaredClosed || periodic,
            periodic: periodic,
            rational: (spline.flags & 4) != 0))
        var points = edge.tessellatedPoints(segmentsPerRadian: 6.0)
        guard points.count >= 2 else { return nil }

        let geometricallyClosed: Bool
        if let first = points.first, let last = points.last {
            geometricallyClosed = first.distance(to: last) <= hatchClosureTolerance(for: points)
        } else {
            geometricallyClosed = false
        }

        if geometricallyClosed && !declaredClosed && !periodic {
            edge = .spline(CADHatchSplineData(
                controlPoints: controlPoints,
                knots: spline.knots,
                degree: degree,
                weights: weights,
                fitPoints: fitPoints,
                startTangent: startTangent,
                endTangent: endTangent,
                closed: true,
                periodic: false,
                rational: (spline.flags & 4) != 0))
            points = edge.tessellatedPoints(segmentsPerRadian: 6.0)
        }

        if declaredClosed || periodic || geometricallyClosed {
            return CADPolyline(points: [points[0], points[points.count / 2]], isClosed: true, hatchEdges: [edge])
        }
        return CADPolyline(points: [points[0], points[points.count - 1]], hatchEdges: [edge])
    }

    private static func hatchCircularArcParameters(
        _ arc: DXFArcEntity
    ) -> (startAngle: Double, sweep: Double) {
        let dxfIsCCW = arc.isCCW != 0
        let startAngle = dxfIsCCW ? -arc.startAngle : arc.startAngle
        let endAngle = dxfIsCCW ? -arc.endAngle : arc.endAngle
        let sweep = normalizedHatchArcSweep(
            start: startAngle,
            end: endAngle,
            isCCW: !dxfIsCCW)
        return (startAngle, sweep)
    }

    private static func normalizedHatchArcSweep(
        start: Double,
        end: Double,
        isCCW: Bool
    ) -> Double {
        let twoPi = Double.pi * 2.0
        let raw = end - start
        let rawMagnitude = abs(raw)
        let wrappedMagnitude = rawMagnitude.truncatingRemainder(dividingBy: twoPi)
        let endpointDistance = min(wrappedMagnitude, abs(twoPi - wrappedMagnitude))

        let isFullCircle = rawMagnitude <= 1e-10
            || abs(rawMagnitude - twoPi) <= 1e-5
            || (rawMagnitude > Double.pi && endpointDistance <= 1e-7)
        if isFullCircle {
            return isCCW ? twoPi : -twoPi
        }

        var sweep = raw.truncatingRemainder(dividingBy: twoPi)
        if isCCW {
            if sweep <= 0.0 { sweep += twoPi }
        } else if sweep >= 0.0 {
            sweep -= twoPi
        }
        return sweep
    }

    private static func hatchClosureTolerance(for points: [Vector3]) -> Double {
        guard let first = points.first else { return 1e-9 }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return max(hypot(maxX - minX, maxY - minY) * 1e-8, 1e-9)
    }

    /// Concatenate loop edges in stored file order when every joint
    /// already connects within tolerance. Returns nil when any joint is
    /// broken so the caller falls back to greedy stitching. An open loop
    /// (last end far from first start, like river hatch 39ED in
    /// historical-center-of-krasnoyarsk.dwg) is returned as-is with
    /// `isClosed == false` so region building can drop it instead of
    /// chord-filling it; greedy must not reorder it.
    static func stitchHatchPathsInFileOrder(
        _ paths: [CADPolyline], toleranceSquared: Double
    ) -> CADPolyline? {
        func endPoint(of path: CADPolyline) -> Vector3? {
            path.hatchEdges.last?.endPoint ?? path.vertices.last?.position
        }
        func startPoint(of path: CADPolyline) -> Vector3? {
            path.hatchEdges.first?.startPoint ?? path.vertices.first?.position
        }
        for index in 0..<(paths.count - 1) {
            guard let tail = endPoint(of: paths[index]),
                  let head = startPoint(of: paths[index + 1])
            else { return nil }
            let dx = tail.x - head.x
            let dy = tail.y - head.y
            let dz = tail.z - head.z
            guard dx * dx + dy * dy + dz * dz <= toleranceSquared else { return nil }
        }
        var out = paths[0]
        for index in 1..<paths.count {
            appendHatchPath(paths[index], to: &out, toleranceSquared: toleranceSquared)
        }
        closeHatchPath(&out, toleranceSquared: toleranceSquared)
        return out.tessellatedPoints().count >= 3 ? out : nil
    }

    private static func stitchHatchPaths(_ paths: [CADPolyline]) -> CADPolyline? {
        guard !paths.isEmpty else { return nil }
        let toleranceSquared = hatchPathStitchToleranceSquared(for: paths)
        // DXF hatch-loop edges are stored in boundary order. Join them
        // in file order when every joint already connects: greedy
        // nearest-neighbor stitching can take a wrong branch at shared
        // vertices on dense maps (e.g. river hatch 9017 in
        // historical-center-of-krasnoyarsk.dwg), reordering edges and
        // opening a closed loop. Fall back to greedy only for unordered input.
        if let inOrder = stitchHatchPathsInFileOrder(paths, toleranceSquared: toleranceSquared) {
            return inOrder
        }
        var used = Array(repeating: false, count: paths.count)
        var out = paths[0]
        used[0] = true
        var usedCount = 1

        func distSq(_ a: Vector3, _ b: Vector3) -> Double {
            let dx = a.x - b.x
            let dy = a.y - b.y
            let dz = a.z - b.z
            return dx * dx + dy * dy + dz * dz
        }

        while usedCount < paths.count {
            guard let tail = out.hatchEdges.last?.endPoint ?? out.vertices.last?.position else { break }
            var bestIndex: Int?
            var reverse = false
            var bestDistance = Double.infinity

            for index in paths.indices where !used[index] {
                let path = paths[index]
                guard let start = path.hatchEdges.first?.startPoint ?? path.vertices.first?.position,
                      let end = path.hatchEdges.last?.endPoint ?? path.vertices.last?.position else { continue }
                let startDistance = distSq(tail, start)
                if startDistance < bestDistance {
                    bestDistance = startDistance
                    bestIndex = index
                    reverse = false
                }
                let endDistance = distSq(tail, end)
                if endDistance < bestDistance {
                    bestDistance = endDistance
                    bestIndex = index
                    reverse = true
                }
            }

            guard let index = bestIndex, bestDistance <= toleranceSquared else { break }
            used[index] = true
            usedCount += 1
            appendHatchPath(reverse ? reversedHatchPath(paths[index]) : paths[index],
                            to: &out, toleranceSquared: toleranceSquared)
        }

        guard usedCount == paths.count else { return nil }
        closeHatchPath(&out, toleranceSquared: toleranceSquared)
        return out.tessellatedPoints().count >= 3 ? out : nil
    }

    private static func appendHatchPath(_ path: CADPolyline, to out: inout CADPolyline, toleranceSquared: Double) {
        guard !path.vertices.isEmpty else { return }
        guard !out.vertices.isEmpty else {
            out = path
            return
        }

        if nearlySamePoint(out.vertices.last!.position, path.vertices[0].position, toleranceSquared: toleranceSquared) {
            out.vertices[out.vertices.count - 1].bulge = path.vertices[0].bulge
            out.vertices[out.vertices.count - 1].endWidth = path.vertices[0].endWidth
            out.vertices.append(contentsOf: path.vertices.dropFirst())
        } else {
            out.vertices.append(contentsOf: path.vertices)
        }
        out.hatchEdges.append(contentsOf: path.hatchEdges)
    }

    private static func reversedHatchPath(_ path: CADPolyline) -> CADPolyline {
        guard !path.vertices.isEmpty else { return path }
        let old = path.vertices
        var reversed: [CADPolylineVertex] = []
        reversed.reserveCapacity(old.count)
        for newIndex in old.indices {
            let oldIndex = old.count - 1 - newIndex
            var vertex = old[oldIndex]
            if oldIndex > 0 {
                vertex.bulge = -old[oldIndex - 1].bulge
                vertex.startWidth = old[oldIndex - 1].endWidth
                vertex.endWidth = old[oldIndex - 1].startWidth
            } else {
                vertex.bulge = path.isClosed ? -old.last!.bulge : 0.0
            }
            reversed.append(vertex)
        }
        return CADPolyline(
            vertices: reversed,
            isClosed: path.isClosed,
            lineTypeGenerationEnabled: path.lineTypeGenerationEnabled,
            curveType: path.curveType,
            hatchEdges: path.hatchEdges.reversed().map { $0.reversed() },
            isHatchBoundaryCarrier: path.isHatchBoundaryCarrier,
            hatchLoopType: path.hatchLoopType,
            hatchSourceBoundaryHandles: path.hatchSourceBoundaryHandles)
    }

    private static func closeHatchPath(_ path: inout CADPolyline, toleranceSquared: Double) {
        let points = path.tessellatedPoints()
        guard points.count >= 3, let first = points.first, let last = points.last else { return }
        if nearlySamePoint(first, last, toleranceSquared: toleranceSquared) {
            if path.vertices.count > 2,
               let rawFirst = path.vertices.first?.position,
               let rawLast = path.vertices.last?.position,
               nearlySamePoint(rawFirst, rawLast, toleranceSquared: toleranceSquared) {
                path.vertices.removeLast()
            }
            path.isClosed = true
        } else if let edgeStart = path.hatchEdges.first?.startPoint,
                  let edgeEnd = path.hatchEdges.last?.endPoint,
                  nearlySamePoint(edgeStart, edgeEnd, toleranceSquared: toleranceSquared) {
            path.isClosed = true
        }
    }

    /// Whether a built hatch loop counts as closed for region building.
    /// Honors the DXF closed flag (`path.isClosed`) and, for paths built
    /// without it, the same stitch tolerance used to join edges, so a
    /// sloppy-but-shut loop still fills while a genuinely open one (like
    /// river hatch 39ED's 3824-unit gap) does not.
    private static func hatchLoopIsClosed(_ path: CADPolyline) -> Bool {
        if path.isClosed { return true }
        var probe = path
        closeHatchPath(&probe, toleranceSquared: hatchPathStitchToleranceSquared(for: [path]))
        return probe.isClosed
    }

    private static func hatchPathStitchToleranceSquared(for paths: [CADPolyline]) -> Double {
        let points = paths.flatMap { $0.tessellatedPoints(segmentsPerRadian: 2.0) }
        guard let first = points.first else { return 1e-4 }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        let dx = maxX - minX
        let dy = maxY - minY
        let diagonal = sqrt(dx * dx + dy * dy)
        let tolerance = min(max(diagonal * 1e-3, 1e-2), 10.0)
        return tolerance * tolerance
    }

    private static func signedArea(_ points: [Vector3]) -> Double {
        guard points.count >= 3 else { return 0.0 }
        var area = 0.0
        for i in points.indices {
            let a = points[i]
            let b = points[(i + 1) % points.count]
            area += a.x * b.y - b.x * a.y
        }
        return area * 0.5
    }

    private static func centroid(_ points: [Vector3]) -> Vector3 {
        guard !points.isEmpty else { return .zero }
        let sum = points.reduce(Vector3.zero) { $0 + $1 }
        return sum / Double(points.count)
    }

    /// Returns a point guaranteed to lie strictly inside `points` (away from
    /// all edges and vertices) for any simple polygon, falling back to the
    /// widest scanline midpoint when the centroid falls outside a concave loop.
    internal static func guaranteedInteriorProbe(_ points: [Vector3]) -> Vector3 {
        guard let first = points.first else { return .zero }
        let center = centroid(points)
        if pointStrictlyInPolygon(center, points) { return center }
        guard points.count >= 3 else { return center }

        let bounds = hatchBounds(points)
        let diag = hypot(bounds.maxX - bounds.minX, bounds.maxY - bounds.minY)
        let yTol = max(diag * 1e-12, 1e-12)

        let sortedY = points.map(\.y).sorted()
        var uniqueY: [Double] = []
        uniqueY.reserveCapacity(sortedY.count)
        for y in sortedY {
            if let prev = uniqueY.last, y - prev <= yTol { continue }
            uniqueY.append(y)
        }
        guard uniqueY.count >= 2 else { return center }

        var gaps: [(height: Double, yMid: Double)] = []
        gaps.reserveCapacity(uniqueY.count - 1)
        for index in 0..<(uniqueY.count - 1) {
            let height = uniqueY[index + 1] - uniqueY[index]
            if height > yTol {
                gaps.append((height, 0.5 * (uniqueY[index] + uniqueY[index + 1])))
            }
        }
        gaps.sort { $0.height > $1.height }

        for (_, yMid) in gaps {
            var intersections: [Double] = []
            var j = points.count - 1
            for i in points.indices {
                let p1 = points[i]
                let p2 = points[j]
                if (p1.y > yMid) != (p2.y > yMid) {
                    let denom = p2.y - p1.y
                    if abs(denom) > 1e-20 {
                        intersections.append(p1.x + (yMid - p1.y) * (p2.x - p1.x) / denom)
                    }
                }
                j = i
            }
            guard intersections.count >= 2 else { continue }
            intersections.sort()

            var bestWidth = 0.0
            var bestX = 0.0
            var k = 0
            while k + 1 < intersections.count {
                let width = intersections[k + 1] - intersections[k]
                if width > bestWidth {
                    bestWidth = width
                    bestX = 0.5 * (intersections[k] + intersections[k + 1])
                }
                k += 2
            }
            if bestWidth > yTol {
                let candidate = Vector3(x: bestX, y: yMid, z: first.z)
                if pointStrictlyInPolygon(candidate, points) {
                    return candidate
                }
            }
        }

        return center
    }

    /// Strict 2D point-in-polygon check that rejects points lying on or within a
    /// scale-aware tolerance of any polygon boundary edge so abutting loops
    /// sharing edges or corner vertices never falsely classify as nested.
    internal static func pointStrictlyInPolygon(_ point: Vector3, _ polygon: [Vector3]) -> Bool {
        guard polygon.count >= 3 else { return false }
        let bounds = hatchBounds(polygon)
        let diag = hypot(bounds.maxX - bounds.minX, bounds.maxY - bounds.minY)
        let tol = max(diag * 1e-9, 1e-10)
        guard point.x >= bounds.minX - tol, point.x <= bounds.maxX + tol,
              point.y >= bounds.minY - tol, point.y <= bounds.maxY + tol else {
            return false
        }

        let tolSq = tol * tol
        var j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[j]
            let b = polygon[i]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lenSq = dx * dx + dy * dy
            let distSq: Double
            if lenSq <= 1e-24 {
                let px = point.x - a.x
                let py = point.y - a.y
                distSq = px * px + py * py
            } else {
                let t = max(0.0, min(1.0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lenSq))
                let px = point.x - (a.x + dx * t)
                let py = point.y - (a.y + dy * t)
                distSq = px * px + py * py
            }
            if distSq <= tolSq {
                return false
            }
            j = i
        }
        return pointInPolygon(point, polygon)
    }

    private static func pointInPolygon(_ point: Vector3, _ polygon: [Vector3]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let pi = polygon[i]
            let pj = polygon[j]
            let crosses = ((pi.y > point.y) != (pj.y > point.y)) &&
                (point.x < (pj.x - pi.x) * (point.y - pi.y) / ((pj.y - pi.y) == 0.0 ? 1e-20 : (pj.y - pi.y)) + pi.x)
            if crosses { inside.toggle() }
            j = i
        }
        return inside
    }

    private static func hatchLWPolylineToPoints(_ polyline: DXFLWPolylineEntity) -> [Vector3] {
        guard !polyline.vertices.isEmpty else { return [] }
        let vertices = polyline.vertices.map {
            var bulge = -$0.bulge
            if !isDefaultExtrusion(polyline.extPoint) && polyline.extPoint.z < 0 { bulge = -bulge }
            return CADPolylineVertex(position: cadLWPoint($0, in: polyline),
                              bulge: bulge,
                              startWidth: $0.startWidth,
                              endWidth: $0.endWidth)
        }
        let path = CADPolyline(vertices: vertices, isClosed: (polyline.flags & 1) != 0)
        return path.hasBulges ? path.tessellatedPoints() : path.points
    }

    private static func hatchPolylineToPoints(_ polyline: DXFPolylineEntity) -> [Vector3] {
        guard !polyline.vertices.isEmpty else { return [] }
        let vertices = polyline.vertices.map {
            var bulge = -$0.bulge
            if polyline.haveExtrusion && polyline.extrusion.z < 0 { bulge = -bulge }
            return CADPolylineVertex(position: cadPolylinePoint($0, in: polyline),
                              bulge: bulge,
                              startWidth: $0.startWidth,
                              endWidth: $0.endWidth)
        }
        let path = CADPolyline(vertices: vertices, isClosed: (polyline.flags & 1) != 0)
        return path.hasBulges ? path.tessellatedPoints() : path.points
    }

    private static func stitchHatchEdges(_ edges: [[Vector3]]) -> [Vector3] {
        guard !edges.isEmpty else { return [] }
        var used = Array(repeating: false, count: edges.count)
        var out = edges[0]
        used[0] = true
        var usedCount = 1
        let toleranceSquared = hatchStitchToleranceSquared(for: edges)

        func distSq(_ a: Vector3, _ b: Vector3) -> Double {
            let dx = a.x - b.x
            let dy = a.y - b.y
            let dz = a.z - b.z
            return dx * dx + dy * dy + dz * dz
        }

        func appendEdge(_ edge: [Vector3]) {
            guard !edge.isEmpty else { return }
            if let tail = out.last, let first = edge.first, distSq(tail, first) <= toleranceSquared {
                out.append(contentsOf: edge.dropFirst())
            } else {
                out.append(contentsOf: edge)
            }
        }

        while usedCount < edges.count {
            guard let tail = out.last else { break }
            var bestIndex: Int?
            var reverse = false
            var bestDistance = Double.infinity

            for index in edges.indices where !used[index] && !edges[index].isEmpty {
                let edge = edges[index]
                let startDistance = distSq(tail, edge[0])
                if startDistance < bestDistance {
                    bestDistance = startDistance
                    bestIndex = index
                    reverse = false
                }
                if let end = edge.last {
                    let endDistance = distSq(tail, end)
                    if endDistance < bestDistance {
                        bestDistance = endDistance
                        bestIndex = index
                        reverse = true
                    }
                }
            }

            guard let index = bestIndex, bestDistance <= toleranceSquared else { break }
            used[index] = true
            usedCount += 1
            if reverse {
                appendEdge(Array(edges[index].reversed()))
            } else {
                appendEdge(edges[index])
            }
        }

        return out
    }

    private static func hatchStitchToleranceSquared(for edges: [[Vector3]]) -> Double {
        let points = edges.flatMap { $0 }
        guard let first = points.first else { return 1e-4 }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        let dx = maxX - minX
        let dy = maxY - minY
        let diagonal = sqrt(dx * dx + dy * dy)
        let tolerance = min(max(diagonal * 1e-3, 1e-2), 10.0)
        return tolerance * tolerance
    }

    private static func cleanAdjacentPoints(_ points: [Vector3], toleranceSquared: Double = 1e-10) -> [Vector3] {
        var out: [Vector3] = []
        out.reserveCapacity(points.count)
        for point in points {
            if let last = out.last, nearlySamePoint(last, point, toleranceSquared: toleranceSquared) {
                continue
            }
            out.append(point)
        }
        if out.count > 1,
           let first = out.first,
           let last = out.last,
           nearlySamePoint(first, last, toleranceSquared: toleranceSquared) {
            out.removeLast()
        }
        return out
    }

    // MARK: - Boundary entity → polyline converters

    /// Convert a HATCH circular edge to a polyline approximation.
    private static func arcToPolyline(_ arc: DXFArcEntity, segments: Int = 64) -> [Vector3] {
        guard arc.radius > 1e-12 else { return [] }
        let center = yflip(arc.basePoint)
        let parameters = hatchCircularArcParameters(arc)
        let startAngle = parameters.startAngle
        let sweep = parameters.sweep
        guard abs(sweep) > 1e-12 else { return [] }

        let n = max(segments, 3)
        var pts: [Vector3] = []
        pts.reserveCapacity(n + 1)
        for i in 0...n {
            let t = Double(i) / Double(n)
            let angle = startAngle + sweep * t
            pts.append(Vector3(x: center.x + arc.radius * cos(angle),
                               y: center.y + arc.radius * sin(angle), z: 0))
        }
        return pts
    }

    /// Convert an ellipse to a polyline approximation
    private static func ellipseToPolyline(_ ellipse: DXFEllipseEntity, segments: Int = 64) -> [Vector3] {
        ellipsePoints(ellipse, segments: segments, honorIsCCW: true)
    }

    private static func normalizedEllipse(_ ellipse: DXFEllipseEntity) -> (major: Vector3, ratio: Double, start: Double, end: Double, isFull: Bool) {
        let twoPi = Double.pi * 2.0
        var major = Vector3(x: ellipse.secPoint.x, y: ellipse.secPoint.y, z: ellipse.secPoint.z)
        var ratio = ellipse.ratio
        var start = ellipse.startParam
        var end = ellipse.endParam
        // A full ellipse is exactly the 0...2pi parameter range (DXF spec).
        // A near-zero span is a degenerate sliver arc (common in 3D->2D
        // projection exports), NOT a full ellipse: promoting spans < 1e-5
        // turned ~1e-6 rad ticks into full ellipses (186-749 Draco.dxf).
        let isFull = abs(abs(end - start) - twoPi) < 1e-5

        if ratio > 1.0 {
            let oldX = major.x
            major.x = -(major.y * ratio)
            major.y = oldX * ratio
            ratio = 1.0 / ratio
            if !isFull {
                let halfPi = Double.pi / 2.0
                if start < halfPi { start += twoPi }
                if end < halfPi { end += twoPi }
                end -= halfPi
                start -= halfPi
            }
        }

        if ellipse.haveExtrusion && ellipse.extrusion.z < 0.0 {
            let oldStart = start
            start = twoPi - end
            end = twoPi - oldStart
        }

        return (major, ratio, start, end, isFull)
    }

    private static func ellipsePoints(_ ellipse: DXFEllipseEntity, segments: Int, honorIsCCW: Bool) -> [Vector3] {
        let normalized = normalizedEllipse(ellipse)
        let center = yflip(ellipse.basePoint)
        let major = normalized.major
        let majorLen = major.magnitude
        let minorLen = majorLen * normalized.ratio
        guard majorLen > 1e-12, minorLen > 1e-12 else { return [] }

        let sweep: Double
        if honorIsCCW {
            sweep = normalizedHatchArcSweep(
                start: normalized.start,
                end: normalized.end,
                isCCW: ellipse.isCCW == 0)
        } else {
            sweep = normalizedHatchArcSweep(
                start: normalized.start,
                end: normalized.end,
                isCCW: true)
        }

        let angle = atan2(major.y, major.x)
        let cosR = cos(angle)
        let sinR = sin(angle)
        let n = max(segments, 3)
        var pts: [Vector3] = []
        pts.reserveCapacity(n + 1)
        for i in 0...n {
            let t = Double(i) / Double(n)
            let param = normalized.start + sweep * t
            let px = majorLen * cos(param)
            let py = minorLen * sin(param)
            let rx = px * cosR - py * sinR
            let ry = px * sinR + py * cosR
            pts.append(Vector3(x: center.x + rx, y: center.y - ry, z: center.z))
        }
        return pts
    }

    /// Convert a spline to a polyline approximation using control points
    private static func splineToPolyline(_ spline: DXFSplineEntity, segments: Int = 64) -> [Vector3] {
        let degree = spline.degree > 0 ? spline.degree : 3
        let knots = spline.knots
        var cps: [Vector3]

        if spline.nControl > 0, !spline.controlPoints.isEmpty {
            cps = spline.controlPoints.map { yflip($0) }
        } else if spline.nFit > 0, !spline.fitPoints.isEmpty {
            return spline.fitPoints.map { yflip($0) }
        } else {
            return []
        }

        var weights = normalizedSplineWeights(spline.weights, controlCount: cps.count)
        let expectedControlCount = knots.count - degree - 1
        if expectedControlCount > cps.count, !cps.isEmpty {
            let baseCPs = cps
            let baseWeights = weights
            for i in 0..<(expectedControlCount - cps.count) {
                cps.append(baseCPs[i % baseCPs.count])
                weights.append(baseWeights[i % baseWeights.count])
            }
        }

        guard degree >= 1, cps.count > degree, knots.count == cps.count + degree + 1 else {
            return cps.count > 1 ? cps : []
        }

        var pts = NURBSEvaluator.evaluateAdaptiveByKnotSpans(
            degree: degree,
            knots: knots,
            controlPoints: cps,
            weights: weights,
            chordTolerance: 0.01,
            maxDepth: 10,
            maxSegments: max(512, segments * 16)
        )

        if pts.count < 2 {
            pts = NURBSEvaluator.evaluateByKnotSpans(
                degree: degree,
                knots: knots,
                controlPoints: cps,
                weights: weights,
                segmentsPerSpan: 12
            )
        }

        if ((spline.flags & 1) != 0 || (spline.flags & 2) != 0),
           let first = pts.first, let last = pts.last,
           !nearlySamePoint(first, last) {
            pts.append(first)
        }

        return pts
    }

    private static func normalizedSplineWeights(_ raw: [Double], controlCount: Int) -> [Double] {
        guard controlCount > 0 else { return [] }
        if raw.count == controlCount {
            return raw.map { $0.isFinite && $0 > 0 ? $0 : 1.0 }
        }
        if raw.isEmpty {
            return Array(repeating: 1.0, count: controlCount)
        }
        var out = raw.prefix(controlCount).map { $0.isFinite && $0 > 0 ? $0 : 1.0 }
        while out.count < controlCount { out.append(1.0) }
        return out
    }

    private static func nearlySamePoint(_ a: Vector3, _ b: Vector3, toleranceSquared: Double = 1e-12) -> Bool {
        (a - b).magnitudeSquared <= toleranceSquared
    }

    // MARK: - Leader

    private static func convertLeader(_ e: DXFEntity, arrowSize: Double, color: ColorRGBA?) -> [CADPrimitive] {
        guard let ld = e as? DXFLeaderEntity, ld.vertices.count >= 2 else { return [] }
        let pts = ld.vertices.map { yflip($0) }
        var prims: [CADPrimitive] = []
        if ld.arrow != 0 {
            let v0 = pts[0]; let v1 = pts[1]
            let dir = (v1 - v0).normalized; let len = min(arrowSize, v0.distance(to: v1) * 0.5)
            let perp = Vector3(x: -dir.y, y: dir.x, z: 0); let wing = len * 0.1875
            let tip = v0 + dir * len
            prims.append(.fillPolygon(points: [v0, tip + perp * wing, tip - perp * wing], color: color))
            prims.append(.line(start: tip, end: v1, color: color))
        }
        for i in (ld.arrow != 0 ? 1 : 0)..<(pts.count - 1) {
            prims.append(.line(start: pts[i], end: pts[i + 1], color: color))
        }
        return prims
    }

    private static func convertMLeader(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        guard let ml = e as? DXFMLeaderEntity else { return [] }
        let style = CADLeaderStyle(
            pathType: ml.pathType == 2 ? .spline : (ml.pathType == 0 ? .none : .straight),
            arrowEnabled: ml.arrowSize > 0,
            arrowSize: ml.arrowSize,
            arrowhead: .closedFilled,
            landingEnabled: ml.landingEnabled,
            doglegEnabled: ml.doglegEnabled,
            doglegLength: ml.branches.compactMap(\.doglegLength).first ?? ml.doglegLength,
            contentGap: ml.landingGap,
            textHeight: ml.textHeight,
            textStyleName: ml.textStyleName,
            textFrameEnabled: ml.textFrameEnabled,
            textAlignment: CADLeaderTextAlignment(rawValue: ml.textAlignment) ?? .left,
            textAngleType: CADLeaderTextAngleType(rawValue: ml.textAngleType) ?? .insertAngle,
            textAttachmentDirection: CADLeaderTextAttachmentDirection(rawValue: ml.attachmentDirection) ?? .horizontal,
            leftAttachment: CADLeaderTextAttachment(rawValue: ml.leftAttachment),
            rightAttachment: CADLeaderTextAttachment(rawValue: ml.rightAttachment),
            topAttachment: CADLeaderTextAttachment(rawValue: ml.topAttachment),
            bottomAttachment: CADLeaderTextAttachment(rawValue: ml.bottomAttachment))
        let contentType: CADLeaderContentType
        switch ml.contentType {
        case 0: contentType = ml.text.isEmpty ? .none : .mtext
        case 1: contentType = .block
        default: contentType = ml.text.isEmpty ? .none : .mtext
        }
        let data = CADLeaderData(
            branches: ml.branches.map { branch in
                CADLeaderBranch(
                    vertices: branch.vertices.map(yflip),
                    doglegDirection: branch.doglegDirection.map(yflip),
                    doglegLength: branch.doglegLength,
                    leaderLineIndex: branch.leaderLineIndex)
            },
            contentType: contentType,
            text: cleanMTextFormatting(ml.text),
            sourceText: ml.text,
            blockName: ml.blockName.isEmpty ? nil : ml.blockName,
            contentPosition: yflip(ml.textPosition),
            contentBasePosition: ml.contentBasePosition.map(yflip),
            contentRotation: -ml.textRotation,
            textWidth: ml.textWidth > 0 ? ml.textWidth : nil,
            textDirection: yflip(ml.textDirection),
            textDirectionNegative: ml.textDirectionNegative,
            textAttachmentPoint: ml.textAttachmentPoint,
            textAttachment: CADLeaderTextAttachment(rawValue: ml.textAttachment),
            textFlowDirection: ml.textFlowDirection,
            styleOverrides: style)
        return CADLeaderGeometry.build(data: data, style: style, blockResolver: { _ in nil }).map {
            applyingColor(color, to: $0)
        }
    }

    private static func applyingColor(_ color: ColorRGBA?, to primitive: CADPrimitive) -> CADPrimitive {
        guard let color else { return primitive }
        switch primitive {
        case .point(let p, _): return .point(position: p, color: color)
        case .line(let a, let b, _): return .line(start: a, end: b, color: color)
        case .rect(let o, let s, _): return .rect(origin: o, size: s, color: color)
        case .fillRect(let o, let s, _): return .fillRect(origin: o, size: s, color: color)
        case .polygon(let points, _): return .polygon(points: points, color: color)
        case .polyline(let path, _): return .polyline(path: path, color: color)
        case .fillPolygon(let points, _): return .fillPolygon(points: points, color: color)
        case .fillComplexPolygon(let outer, let holes, _): return .fillComplexPolygon(outer: outer, holes: holes, color: color)
        case .circle(let center, let radius, _): return .circle(center: center, radius: radius, color: color)
        case .arc(let center, let radius, let start, let end, _): return .arc(center: center, radius: radius, startAngle: start, endAngle: end, color: color)
        case .spline(let points, let knots, let degree, let weights, _): return .spline(controlPoints: points, knots: knots, degree: degree, weights: weights, color: color)
        case .penStroke: return primitive
        case .text(let position, let text, let height, let rotation, let style, let ah, let av, let width, _):
            return .text(position: position, text: text, height: height, rotation: rotation, style: style, alignH: ah, alignV: av, mtextWidth: width, color: color)
        default: return primitive
        }
    }

    // MARK: - Image

    private static func convertImage(_ e: DXFEntity, color: ColorRGBA?) -> [CADPrimitive] {
        guard let img = e as? DXFImageEntity else { return [] }
        let ins = yflip(img.basePoint)
        let uPerPixel = yflip(img.secPoint)
        let vPerPixel = yflip(img.vVector)
        let u = uPerPixel * (img.sizeU > 0 ? img.sizeU : 1.0)
        let v = vPerPixel * (img.sizeV > 0 ? img.sizeV : 1.0)
        let imageName = !img.imageFilePath.isEmpty ? img.imageFilePath : String(format: "%X", img.ref)
        // Clip boundary is in pixel coordinates; map into local space.
        var clipBoundary: [Vector3]? = nil
        if img.clip != 0, img.clipBoundary.count >= 2 {
            var points = img.clipBoundary
            if points.count == 2 {
                let a = points[0], b = points[1]
                points = [a, Vector3(x: b.x, y: a.y, z: 0), b, Vector3(x: a.x, y: b.y, z: 0)]
            }
            clipBoundary = points.map { p in
                Vector3(
                    x: ins.x + uPerPixel.x * p.x + vPerPixel.x * p.y,
                    y: ins.y + uPerPixel.y * p.x + vPerPixel.y * p.y,
                    z: ins.z)
            }
        }
        return [.image(insertion: ins, uAxis: u, vAxis: v,
                      imageName: imageName, clipBoundary: clipBoundary, tint: nil)]
    }

    /// PDFUNDERLAY → image primitive over the referenced page. Page
    /// size is unknown until the loader opens the file, so axes start
    /// at the placeholder page size and are resynced on load.
    private static func convertUnderlay(_ e: DXFEntity) -> [CADPrimitive] {
        guard let u = e as? DXFUnderlayEntity, !u.definitionName.isEmpty else { return [] }
        let params = CADPdfUnderlayParams()
        let axes = Self.underlayAxes(
            scaleX: u.scaleX, scaleY: u.scaleY, rotationDeg: u.rotationDeg,
            pageWidth: params.pageWidthPoints, pageHeight: params.pageHeightPoints)
        let ins = yflip(u.basePoint)
        var clipBoundary: [Vector3]? = nil
        if u.flags & 1 != 0, u.boundary.count >= 2 {
            var points = u.boundary
            if points.count == 2 {
                let a = points[0], b = points[1]
                points = [a, Vector3(x: b.x, y: a.y, z: 0), b, Vector3(x: a.x, y: b.y, z: 0)]
            }
            // Boundary is OCS-unscaled relative to insertion: apply
            // scale + rotation in DXF space, then flip into internal.
            let rad = u.rotationDeg * .pi / 180
            let cosr = cos(rad), sinr = sin(rad)
            clipBoundary = points.map { p in
                let sx = p.x * u.scaleX, sy = p.y * u.scaleY
                let dxf = Vector3(
                    x: u.basePoint.x + sx * cosr - sy * sinr,
                    y: u.basePoint.y + sx * sinr + sy * cosr,
                    z: u.basePoint.z)
                return yflip(dxf)
            }
        }
        return [.image(insertion: ins, uAxis: axes.u, vAxis: axes.v,
                      imageName: u.definitionName, clipBoundary: clipBoundary, tint: nil)]
    }

    /// Internal-space U/V axes for an underlay instance.
    public static func underlayAxes(
        scaleX: Double, scaleY: Double, rotationDeg: Double,
        pageWidth: Double, pageHeight: Double
    ) -> (u: Vector3, v: Vector3) {
        let rad = rotationDeg * .pi / 180
        let cosr = cos(rad), sinr = sin(rad)
        let uDXF = Vector3(x: pageWidth * scaleX * cosr, y: pageWidth * scaleX * sinr, z: 0)
        let vDXF = Vector3(x: -pageHeight * scaleY * sinr, y: pageHeight * scaleY * cosr, z: 0)
        return (yflip(uDXF), yflip(vDXF))
    }

    // MARK: - Helpers

    private static func resolveEntityColor(_ e: DXFEntity) -> ColorRGBA? {
        if e.color24 >= 0 || (e.color > 0 && e.color < 256) {
            return DXFColorTable.aciToRGBA(e.color, color24: e.color24)
        }
        return nil
    }

    public static func cleanTextFormatting(_ text: String, entityType: DXFEType) -> String {
        guard entityType != .mTEXT else {
            return cleanMTextFormatting(text)
        }

        var clean = ""
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            let nextI = text.index(after: i)
            guard nextI < text.endIndex else {
                clean.append(c)
                break
            }

            if c == "^" {
                switch text[nextI] {
                case "I", "i":
                    clean.append("\t")
                    i = text.index(after: nextI)
                    continue
                case "J", "j", "M", "m":
                    clean.append("\n")
                    i = text.index(after: nextI)
                    continue
                case "^":
                    clean.append("^")
                    i = text.index(after: nextI)
                    continue
                default:
                    break
                }
            }

            clean.append(c)
            i = nextI
        }
        return clean
    }

    public static func cleanMTextFormatting(_ text: String) -> String {
        var clean = ""; var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c == "{" || c == "}" {
                i = text.index(after: i)
                continue
            }
            let nextI = text.index(after: i)
            guard nextI < text.endIndex else { clean.append(c); break }
            let next = text[nextI]
            if c == "^" {
                switch next {
                case "I", "i":
                    clean.append("\t")
                    i = text.index(after: nextI)
                    continue
                case "J", "j", "M", "m":
                    clean.append("\n")
                    i = text.index(after: nextI)
                    continue
                case "^":
                    clean.append("^")
                    i = text.index(after: nextI)
                    continue
                default:
                    break
                }
            }
            if c == "\\" || c == "¥" {
                switch next {
                case "P": clean.append("\n"); i = text.index(after: nextI)
                case "L", "l": clean.append("%%u"); i = text.index(after: nextI)
                case "O", "o": i = text.index(after: nextI)
                case "\\", "¥", "{", "}": clean.append(String(next)); i = text.index(after: nextI)
                default:
                    if Set("fFcChHsStTwWaAqQp").contains(next) {
                        var j = text.index(after: nextI)
                        while j < text.endIndex, text[j] != ";" { j = text.index(after: j) }
                        i = j < text.endIndex ? text.index(after: j) : text.endIndex
                    } else { i = nextI }
                }
            } else if c == "{" || c == "}" { i = nextI }
            else { clean.append(c); i = nextI }
        }
        return clean
    }

    private static func simplifyIfNeeded(_ path: CADPolyline) -> CADPolyline {
        guard simplifyPolylines, !path.hasBulges, path.vertices.count > 200 else { return path }
        // Never decimate PEDIT Fit/Spline output: generated vertices are the
        // curve. RDP on raw points would also silently drop the curve state.
        guard path.curveType == .none,
              !path.vertices.contains(where: { $0.kind != .normal })
        else { return path }
        let bb = BoundingBox3D(from: path.points)
        let diag = max(bb.size.x, bb.size.y); let tol = max(diag * 0.002, 0.01)
        var simplified = rdp(path.points, tolerance: tol)
        let minPts = path.isClosed ? 3 : 2
        if simplified.count < minPts {
            simplified = path.isClosed ? [bb.min, Vector3(x: bb.max.x, y: bb.min.y), bb.max, Vector3(x: bb.min.x, y: bb.max.y)]
                                       : [path.points.first!, path.points.last!]
        }
        return CADPolyline(points: simplified, isClosed: path.isClosed, lineTypeGenerationEnabled: path.lineTypeGenerationEnabled)
    }

    internal static func rdp(_ pts: [Vector3], tolerance: Double) -> [Vector3] {
        guard pts.count > 2 else { return pts }
        var keep = [Bool](repeating: false, count: pts.count)
        keep[0] = true; keep[pts.count - 1] = true
        func perpDist(_ p: Vector3, _ a: Vector3, _ b: Vector3) -> Double {
            let ab = b - a; let ap = p - a
            let len2 = ab.x * ab.x + ab.y * ab.y
            guard len2 > 1e-12 else { return p.distance(to: a) }
            let t = max(0, min(1, (ap.x * ab.x + ap.y * ab.y) / len2))
            return p.distance(to: a + ab * t)
        }
        func simplify(_ start: Int, _ end: Int) {
            guard end > start + 1 else { return }
            var maxDist = 0.0; var maxIdx = start
            for i in (start + 1)..<end {
                let d = perpDist(pts[i], pts[start], pts[end])
                if d > maxDist { maxDist = d; maxIdx = i }
            }
            if maxDist > tolerance { keep[maxIdx] = true; simplify(start, maxIdx); simplify(maxIdx, end) }
        }
        simplify(0, pts.count - 1)
        return pts.enumerated().compactMap { keep[$0.offset] ? $0.element : nil }
    }

    private static func hatchBoundaryTransform(for hatch: DXFHatchEntity) -> Transform3D {
        let hasElevation = hatch.basePoint.magnitudeSquared > 1e-24
        let hasExtrusion = hatch.haveExtrusion && !isDefaultExtrusion(hatch.extrusion)
        guard hasElevation || hasExtrusion else { return .identity }

        var az = hasExtrusion ? hatch.extrusion : Vector3(x: 0, y: 0, z: 1)
        var magnitude = az.magnitude
        if magnitude < 1e-12 {
            az = Vector3(x: 0, y: 0, z: 1)
            magnitude = 1.0
        }
        az = az / magnitude

        var ax: Vector3
        if abs(az.x) < 0.015625 && abs(az.y) < 0.015625 {
            ax = Vector3(x: az.z, y: 0, z: -az.x)
        } else {
            ax = Vector3(x: -az.y, y: az.x, z: 0)
        }
        ax = ax.normalized
        let ay = az.cross(ax).normalized

        let elevation = yflip(ocsToWcs(hatch.basePoint, extrusion: az))
        return Transform3D(raw: [
             ax.x, -ay.x,  az.x, elevation.x,
            -ax.y,  ay.y, -az.y, elevation.y,
             ax.z, -ay.z,  az.z, elevation.z,
             0,     0,      0,    1
        ])
    }

    private static func transformedPlanarAngle(
        _ angle: Double,
        by transform: Transform3D
    ) -> Double {
        let origin = transform.transformPoint(.zero)
        let direction = transform.transformPoint(Vector3(
            x: cos(angle),
            y: sin(angle),
            z: 0)) - origin
        guard direction.magnitude > 1e-12 else { return angle }
        return atan2(direction.y, direction.x)
    }

    private static func arcPrimitiveAngles(
        _ arc: DXFArcEntity
    ) -> (start: Double, end: Double) {
        var start = arc.startAngle
        var end = arc.endAngle

        let mirroredPlanarExtrusion = arc.haveExtrusion
            && abs(arc.extrusion.x) < 0.015625
            && abs(arc.extrusion.y) < 0.015625
            && arc.extrusion.z < 0.0

        if mirroredPlanarExtrusion {
            let transformedStart = Double.pi - start
            let transformedEnd = Double.pi - end
            start = transformedEnd
            end = transformedStart
        }

        if arc.isCCW == 0 {
            return (-start, -end)
        }
        return (-end, -start)
    }

    private static func cadLWPoint(_ vertex: DXFVertex2D, in polyline: DXFLWPolylineEntity) -> Vector3 {
        let raw = Vector3(x: vertex.x, y: vertex.y, z: polyline.elevation)
        let extrusion = isDefaultExtrusion(polyline.extPoint) ? nil : polyline.extPoint
        return cadPoint(raw, extrusion: extrusion)
    }

    private static func cadPolylinePoint(_ vertex: DXFVertexEntity, in polyline: DXFPolylineEntity) -> Vector3 {
        cadPoint(vertex.basePoint, extrusion: polyline.haveExtrusion ? polyline.extrusion : nil)
    }

    private static func cadPoint(_ point: Vector3, extrusion: Vector3?) -> Vector3 {
        guard let extrusion, !isDefaultExtrusion(extrusion) else { return yflip(point) }
        return yflip(ocsToWcs(point, extrusion: extrusion))
    }

    /// Shared with the Lisp dimension builder (group 210): same OCS math as
    /// import, minus the file-only Y-flip. Zero extrusion defaults to +Z.
    static func isDefaultExtrusion(_ n: Vector3) -> Bool {
        abs(n.x) < 1e-12 && abs(n.y) < 1e-12 && abs(n.z - 1.0) < 1e-12
    }

    static func ocsToWcs(_ point: Vector3, extrusion n: Vector3) -> Vector3 {
        var az = n
        var mag = sqrt(az.x * az.x + az.y * az.y + az.z * az.z)
        if mag < 1e-12 {
            az = Vector3(x: 0, y: 0, z: 1)
            mag = 1.0
        }
        az.x /= mag; az.y /= mag; az.z /= mag

        var ax: Vector3
        if abs(az.x) < 0.015625 && abs(az.y) < 0.015625 {
            ax = Vector3(x: az.z, y: 0, z: -az.x)
        } else {
            ax = Vector3(x: -az.y, y: az.x, z: 0)
        }
        mag = sqrt(ax.x * ax.x + ax.y * ax.y + ax.z * ax.z)
        if mag > 1e-12 { ax.x /= mag; ax.y /= mag; ax.z /= mag }

        var ay = Vector3(
            x: az.y * ax.z - az.z * ax.y,
            y: az.z * ax.x - az.x * ax.z,
            z: az.x * ax.y - az.y * ax.x)
        mag = sqrt(ay.x * ay.x + ay.y * ay.y + ay.z * ay.z)
        if mag > 1e-12 { ay.x /= mag; ay.y /= mag; ay.z /= mag }

        return Vector3(
            x: ax.x * point.x + ay.x * point.y + az.x * point.z,
            y: ax.y * point.x + ay.y * point.y + az.y * point.z,
            z: ax.z * point.x + ay.z * point.y + az.z * point.z)
    }

    /// Convert Vector3 → ZephyrCore.Vector3 with Y-flip
    private static func yflip(_ v: Vector3) -> Vector3 {
        Vector3(x: v.x, y: -v.y, z: v.z)
    }

    private static func yflipVector(_ v: Vector3) -> Vector3 {
        Vector3(x: v.x, y: -v.y, z: v.z)
    }

    private static func rgbToRGBA(_ rgb: Int32) -> ColorRGBA {
        ColorRGBA(r: UInt8((rgb >> 16) & 0xFF), g: UInt8((rgb >> 8) & 0xFF), b: UInt8(rgb & 0xFF))
    }
}