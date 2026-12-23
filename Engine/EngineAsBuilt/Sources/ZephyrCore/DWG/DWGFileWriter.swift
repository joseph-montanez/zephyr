import Foundation

// =========================================================================
// MARK: - DWGFileWriter (AC1015 / R2000)
//
// Assembles a complete R2000 DWG file from Zephyr drawing views:
// handles are allocated sequentially in emission order, objects are
// written through DWGObjectWriter, sections through the section
// writers, and the linear AC15 container is laid out per
// file_header_ac15 (MPL-2.0 port; see NativeDWGCodec.swift).
//
// V1 scope: layers, text styles, linetypes, block definitions, and
// point/line/circle/arc + INSERT entities in model/paper space.
// Unsupported geometry throws instead of silently dropping content.
// =========================================================================

/// Output container/version for the native file writer.
public enum DWGWriteTarget: Sendable {
    case ac1015
    case ac1018
    case ac1021
    case ac1024
    case ac1027
    case ac1032

    public var tier: DWGFileTier {
        switch self {
        case .ac1015: return .ac15
        case .ac1018: return .ac18
        case .ac1021: return .ac21
        case .ac1024, .ac1027, .ac1032: return .ac24
        }
    }
    public var dxfVersionRaw: String {
        switch self {
        case .ac1015: return "AC1015"
        case .ac1018: return "AC1018"
        case .ac1021: return "AC1021"
        case .ac1024: return "AC1024"
        case .ac1027: return "AC1027"
        case .ac1032: return "AC1032"
        }
    }
    /// File-header maintenance byte (0 keeps section layout at the base form).
    public var maintenanceVersion: UInt8 { 0 }
    public var auxInternalVersion: Int16 {
        switch self {
        case .ac1015: return 23
        case .ac1018: return 25
        case .ac1021: return 27
        case .ac1024: return 29
        case .ac1027: return 31
        case .ac1032: return 33
        }
    }
    public var isPaged: Bool { self != .ac1015 }
}

public enum DWGFileWriter {

    private struct PlanEntity {
        var dwgHandle: UInt64
        var write: (DWGObjectWriter, DWGEntityWriteCommon) -> Void
    }

    public static func writeAC1015(views: [DrawingView]) throws -> [UInt8] {
        try write(views: views, target: .ac1015)
    }

    public static func write(
        views: [DrawingView], target: DWGWriteTarget = .ac1015,
        namedSetups: [CADNamedPageSetup] = [], tileMode: Int = 1
    ) throws -> [UInt8] {
        guard let firstDoc = views.first?.document else {
            throw NativeDWGError.notImplemented("Native DWG write of an empty view list")
        }

        // MARK: Collect layers / styles / blocks (union by name)
        var layersByName: [String: Layer] = [:]
        var layerOrder: [String] = []
        var blocksByName: [String: CADBlock] = [:]
        var blockOrder: [String] = []
        var textStylesByName: [String: CADTextStyle] = [:]
        for view in views {
            for layer in view.document.allLayers {
                if layersByName[layer.name] == nil {
                    layersByName[layer.name] = layer
                    layerOrder.append(layer.name)
                }
            }
            for block in view.document.allBlocks where block.xrefDescriptor == nil {
                let key = block.name.uppercased()
                if blocksByName[key] == nil {
                    blocksByName[key] = block
                    blockOrder.append(key)
                }
            }
            for (name, style) in view.document.textStyles where textStylesByName[name] == nil {
                textStylesByName[name] = style
            }
        }
        if layersByName["0"] == nil {
            layersByName["0"] = Layer(name: "0")
            layerOrder.insert("0", at: 0)
        }
        if textStylesByName["Standard"] == nil {
            textStylesByName["Standard"] = .standard
        }

        // MARK: Handle allocation (emission order)
        var nextHandle: UInt64 = 1
        func alloc() -> UInt64 {
            defer { nextHandle += 1 }
            return nextHandle
        }
        let blockControlH = alloc()
        let layerControlH = alloc()
        let styleControlH = alloc()
        let ltypeControlH = alloc()
        let viewControlH = alloc()
        let ucsControlH = alloc()
        let vportControlH = alloc()
        let appidControlH = alloc()
        let dimstyleControlH = alloc()
        let vpentControlH: UInt64 = target == .ac1015 ? alloc() : 0

        var layerHandles: [String: UInt64] = [:]
        for name in layerOrder.sorted() { layerHandles[name] = alloc() }
        let sortedLayerNames = layerOrder.sorted()
        var styleHandles: [String: UInt64] = [:]
        for name in textStylesByName.keys.sorted() { styleHandles[name] = alloc() }
        var linetypeNames = ["ByBlock", "ByLayer", "Continuous"]
        for name in firstDoc.linetypePatterns.keys.sorted()
        where !linetypeNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            linetypeNames.append(name)
        }
        var linetypeHandles: [String: UInt64] = [:]
        for name in linetypeNames { linetypeHandles[name.uppercased()] = alloc() }
        let acadAppIdH = alloc()
        // ZEPHYR_VP regapp carries viewport display-locked, stable
        // IDs and VPOVR override records as EED (same payload the
        // DXF writer emits as xdata). Only registered when some
        // sheet stores floating viewports.
        let needsViewportXData = views.contains {
            $0.kind == .sheet && !$0.document.storedViewportDefinitions.isEmpty
        }
        let zephyrVPAppIdH: UInt64 = needsViewportXData ? alloc() : 0
        let dimStyleEntryH = alloc()
        let vportEntryH = alloc()
        let placeholderH = alloc()
        let rootDictH = alloc()
        let groupDictH = alloc()
        let mlineDictH = alloc()
        let layoutDictH = alloc()
        let plotSettingsDictH = alloc()
        let plotStyleNameDictH = alloc()
        let modelLayoutH = alloc()
        // Sheet views in tab order; each gets its own paper-space
        // block (*Paper_Space, *Paper_Space0, ...) and LAYOUT.
        let sheetViews = views.filter { $0.kind == .sheet }
        var sheetLayoutHandles: [UInt64] = []
        for _ in sheetViews { sheetLayoutHandles.append(alloc()) }
        // Files with no sheet view still need one paper layout so
        // the output opens with a Layout1 tab (previous behavior).
        if sheetViews.isEmpty { sheetLayoutHandles.append(alloc()) }
        var namedSetupHandles: [UInt64] = []
        for _ in namedSetups { namedSetupHandles.append(alloc()) }

        struct BlockPlan {
            var name: String
            var headerHandle: UInt64
            var beginHandle: UInt64
            var endHandle: UInt64
            var entityHandles: [UInt64] = []
            var source: CADBlock?
            var isModel = false
            /// -1 = model/user block; >= 0 = index into sheetViews.
            var sheetIndex = -1
            var isPaper: Bool { sheetIndex >= 0 }
        }
        var blockPlans: [BlockPlan] = []
        var modelPlan = BlockPlan(
            name: "*Model_Space", headerHandle: alloc(),
            beginHandle: alloc(), endHandle: 0, isModel: true)
        var paperPlans: [BlockPlan] = []
        for index in 0..<max(sheetViews.count, 1) {
            paperPlans.append(BlockPlan(
                name: index == 0 ? "*Paper_Space" : "*Paper_Space\(index - 1)",
                headerHandle: alloc(), beginHandle: alloc(), endHandle: 0,
                sheetIndex: index))
        }
        func paperHeaderHandle(_ sheetIndex: Int) -> UInt64 {
            paperPlans[max(0, sheetIndex)].headerHandle
        }
        func ownerHandle(forSheet sheetIndex: Int) -> UInt64 {
            sheetIndex >= 0 ? paperHeaderHandle(sheetIndex) : modelPlan.headerHandle
        }

        // Convert view/block geometry into write-ready entities first so
        // unsupported content fails before any bytes are produced.
        func primCommon(layerID: UUID) -> DWGEntityWriteCommon {
            var common = DWGEntityWriteCommon(handle: 0)
            let layerName = views.lazy.compactMap { $0.document.allLayers.first { $0.handle == layerID } }.first?.name
            common.layerHandle = layerName.flatMap { layerHandles[$0] } ?? layerHandles["0"] ?? 0
            return common
        }
        func dwgPoint(_ p: Vector3) -> Vector3 { Vector3(x: p.x, y: -p.y, z: p.z) }
        // Pattern may be a registry key (imported definition lines);
        // the DWG record needs the real pattern name plus the
        // serialized definition lines, mirroring DXFWriterBridge.
        func dwgHatchData(pattern: String, scale: Double, angle: Double, loops: [CADPolyline]) -> DWGHatchData {
            let exportName = DXFHatchGenerator.patternExportName(for: pattern)
            let isSolid = exportName == "SOLID"
            var lines: [DXFHatchPatternLineData] = []
            if !isSolid,
               let definition = DXFHatchGenerator.patternDefinition(for: pattern),
               !definition.lines.isEmpty {
                lines = DXFWriterBridge.serializedPatternLines(
                    definition.lines, scale: scale,
                    hatchAngleDegrees: -angle * 180.0 / .pi)
            }
            return DWGHatchData(
                patternName: exportName, isSolid: isSolid,
                patternAngle: -angle, patternScale: scale,
                patternLines: lines, loops: loops)
        }
        func dwgColor(_ color: ColorRGBA?) -> DWGColorValue {
            guard let color else { return .byLayer }
            return .rgb(r: color.r, g: color.g, b: color.b)
        }
        func applyTransform(_ t: Transform3D, _ p: Vector3) -> Vector3 {
            let m = t.rawElements
            return Vector3(
                x: m[0] * p.x + m[1] * p.y + m[2] * p.z + m[3],
                y: m[4] * p.x + m[5] * p.y + m[6] * p.z + m[7],
                z: m[8] * p.x + m[9] * p.y + m[10] * p.z + m[11])
        }

        func writePrim(
            _ prim: CADPrimitive, common: DWGEntityWriteCommon,
            textXData: [String: XDataValue] = [:]
        ) -> (DWGObjectWriter, DWGEntityWriteCommon) -> Void {
            func unsupported() -> (DWGObjectWriter, DWGEntityWriteCommon) -> Void {
                { _, _ in }
            }
            _ = unsupported
            switch prim {
            case .point(let pos, let color):
                let p = dwgPoint(pos)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writePoint(common: c, location: p)
                }
            case .line(let s, let e, let color):
                let a = dwgPoint(s), b = dwgPoint(e)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeLine(common: c, start: a, end: b)
                }
            case .circle(let center, let radius, let color):
                let ctr = dwgPoint(center)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeCircle(common: c, center: ctr, radius: radius)
                }
            case .arc(let center, let radius, let startAngle, let endAngle, let color):
                let ctr = dwgPoint(center)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeArc(
                        common: c, center: ctr, radius: radius,
                        startAngle: -endAngle, endAngle: -startAngle)
                }
            case .ellipse(let center, let major, let ratio, let color):
                let ctr = dwgPoint(center)
                let axis = Vector3(x: major.x, y: -major.y, z: major.z)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeEllipse(common: c, center: ctr, majorAxis: axis, minorRatio: ratio)
                }
            case .spline(let controls, let knots, let degree, let weights, let color):
                let pts = controls.map(dwgPoint)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeSpline(
                        common: c, degree: degree, knots: knots,
                        controlPoints: pts, weights: weights)
                }
            case .text(let pos, let text, let height, let rotation, let style, let alignH, let alignV, let mtextWidth, let color):
                let col = dwgColor(color)
                let styleHandle = styleHandles[style ?? "Standard"] ?? styleHandles["Standard"] ?? 0
                func xString(_ key: String) -> String? {
                    if case .string(let s)? = textXData[key] { return s }
                    return nil
                }
                func xDouble(_ key: String) -> Double? {
                    if case .double(let v)? = textXData[key] { return v }
                    return nil
                }
                func xInt(_ key: String) -> Int? {
                    if case .int(let v)? = textXData[key] { return v }
                    return nil
                }
                // Same MTEXT classification as DXFWriterBridge: a
                // zero-width MTEXT (prim width nil) is still an MTEXT
                // when its xdata says so.
                let rawMText = xString("dxf.mtextRaw")
                let isMText = mtextWidth != nil
                    || rawMText != nil
                    || text.contains("\n")
                    || text.contains("\\P")
                    || xString("dxf.textEntityType")?.uppercased() == "MTEXT"
                if isMText {
                    let attachment: Int16 = {
                        switch (alignH, alignV) {
                        case (0, 3): return 1
                        case (1, 3): return 2
                        case (2, 3): return 3
                        case (0, 2): return 4
                        case (1, 2): return 5
                        case (2, 2): return 6
                        case (0, _): return 7
                        case (1, _): return 8
                        default: return 9
                        }
                    }()
                    // Same raw-value resolution as DXFWriterBridge:
                    // stored raw string, then serialized formatted
                    // text, then plain text with newlines as \P.
                    let value: String
                    if let rawMText, !rawMText.isEmpty {
                        value = rawMText
                    } else if let json = xString("dxf.formattedText"),
                              let jsonData = json.data(using: .utf8),
                              let formatted = try? JSONDecoder().decode(
                                FormattedText.self, from: jsonData) {
                        value = MTEXTFormatter.serialize(formatted)
                    } else {
                        value = text
                            .replacingOccurrences(of: "\r\n", with: "\\P")
                            .replacingOccurrences(of: "\n", with: "\\P")
                            .replacingOccurrences(of: "\r", with: "\\P")
                    }
                    let data = DWGMTextData(
                        insertionPoint: dwgPoint(pos),
                        xDirection: Vector3(x: cos(-rotation), y: sin(-rotation), z: 0),
                        rectangleWidth: mtextWidth ?? xDouble("dxf.mtextWidth") ?? 0,
                        height: height,
                        attachmentPoint: attachment, value: value,
                        styleHandle: styleHandle,
                        drawingDirection: Int16(clamping: xInt("dxf.mtextDirection") ?? 1),
                        lineSpacingStyle: Int16(clamping: xInt("dxf.mtextLineSpacingStyle") ?? 1),
                        lineSpacingFactor: xDouble("dxf.mtextLineSpacing") ?? 1.0)
                    return { w, common in
                        var c = common; c.color = col
                        w.writeMText(common: c, mtext: data)
                    }
                }
                var alignmentPoint = dwgPoint(pos)
                if alignH == 3 || alignH == 5,
                   let fitWidth = xDouble("dxf.textFitWidth"), fitWidth > 0 {
                    // Fit/Aligned: second point one span along the
                    // baseline from the prim origin (DXFWriterBridge).
                    let second = Vector3(
                        x: pos.x + fitWidth * cos(rotation),
                        y: pos.y + fitWidth * sin(rotation), z: pos.z)
                    alignmentPoint = dwgPoint(second)
                }
                let data = DWGTextData(
                    insertionPoint: dwgPoint(pos), alignmentPoint: alignmentPoint,
                    height: height, rotation: -rotation, value: text,
                    horizontalAlignment: Int16(alignH),
                    verticalAlignment: Int16(alignV),
                    styleHandle: styleHandle,
                    widthFactor: xDouble("dxf.textWidthScale"),
                    oblique: xDouble("dxf.textOblique").map { $0 * .pi / 180.0 },
                    generationFlags: Int16(clamping: xInt("dxf.textGenerationFlags") ?? 0))
                return { w, common in
                    var c = common; c.color = col
                    w.writeText(common: c, text: data)
                }
            case .fillPolygon(let points, let color) where points.count == 3 || points.count == 4:
                let pts = points.map(dwgPoint)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeSolid(common: c, corners: pts)
                }
            case .polygon(let points, let color) where points.count == 4:
                let pts = points.map(dwgPoint)
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeFace3D(common: c, corners: pts)
                }
            case .ray(let start, let direction, let color):
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeRay(common: c, base: dwgPoint(start), direction: dwgPoint(direction))
                }
            case .xline(let point, let direction, let color):
                let col = dwgColor(color)
                return { w, common in
                    var c = common; c.color = col
                    w.writeXLine(common: c, base: dwgPoint(point), direction: dwgPoint(direction))
                }
            case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, let color, _):
                let col = dwgColor(color)
                func flipLoop(_ loop: CADPolyline) -> CADPolyline {
                    CADPolyline(
                        vertices: loop.vertices.map { v in
                            CADPolylineVertex(
                                position: dwgPoint(v.position), bulge: -v.bulge,
                                startWidth: v.startWidth, endWidth: v.endWidth)
                        },
                        isClosed: loop.isClosed,
                        lineTypeGenerationEnabled: loop.lineTypeGenerationEnabled)
                }
                let hatch = dwgHatchData(
                    pattern: pattern, scale: scale, angle: angle,
                    loops: ([boundary] + holes).map(flipLoop))
                return { w, common in
                    var c = common; c.color = col
                    w.writeHatch(common: c, hatch: hatch)
                }
            case .hatch(let boundary, let pattern, let scale, let angle, let color, _):
                let col = dwgColor(color)
                let loop = CADPolyline(
                    vertices: boundary.map {
                        CADPolylineVertex(position: dwgPoint($0))
                    },
                    isClosed: true)
                let hatch = dwgHatchData(
                    pattern: pattern, scale: scale, angle: angle, loops: [loop])
                return { w, common in
                    var c = common; c.color = col
                    w.writeHatch(common: c, hatch: hatch)
                }
            case .polyline(let path, let color):
                let col = dwgColor(color)
                let flipped = CADPolyline(
                    vertices: path.vertices.map { v in
                        CADPolylineVertex(
                            position: dwgPoint(v.position), bulge: -v.bulge,
                            startWidth: v.startWidth, endWidth: v.endWidth)
                    },
                    isClosed: path.isClosed,
                    lineTypeGenerationEnabled: path.lineTypeGenerationEnabled)
                let elevation = path.vertices.first?.position.z ?? 0
                return { w, common in
                    var c = common; c.color = col
                    w.writeLWPolyline(common: c, polyline: flipped, elevation: elevation)
                }
            default:
                return { _, _ in }
            }
        }

        func isSupported(_ prim: CADPrimitive) -> Bool {
            switch prim {
            case .point, .line, .circle, .arc, .ellipse, .spline, .text,
                 .ray, .xline, .polyline, .hatchPath, .hatch:
                return true
            case .fillPolygon(let points, _):
                return points.count == 3 || points.count == 4
            case .polygon(let points, _):
                return points.count == 4
            default: return false
            }
        }

        func bakeEntity(_ entity: CADEntity) throws -> [(common: DWGEntityWriteCommon, body: (DWGObjectWriter, DWGEntityWriteCommon) -> Void)] {
            if entity.blockID != nil {
                // Insert handled separately by caller.
                return []
            }
            guard let prims = entity.localGeometry else { return [] }
            var out: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)] = []
            for prim in prims {
                guard isSupported(prim) else {
                    throw NativeDWGError.notImplemented(
                        "Native DWG write of primitive \(prim)")
                }
                var common = primCommon(layerID: entity.layerID)
                common.handle = 0 // assigned by caller
                // Bake entity transform into geometry (translation/rotation/uniform scale).
                let t = entity.transform
                let baked: CADPrimitive
                if t == .identity {
                    baked = prim
                } else {
                    switch prim {
                    case .point(let p, let color):
                        baked = .point(position: applyTransform(t, p), color: color)
                    case .line(let s, let e, let color):
                        baked = .line(start: applyTransform(t, s), end: applyTransform(t, e), color: color)
                    case .circle(let c, let r, let color):
                        let scale = t.scale
                        guard abs(scale.x - scale.y) < 1e-9 else {
                            throw NativeDWGError.notImplemented(
                                "Native DWG write of non-uniformly scaled circle")
                        }
                        baked = .circle(center: applyTransform(t, c), radius: r * scale.x, color: color)
                    case .arc(let c, let r, let s, let e, let color):
                        let scale = t.scale
                        guard abs(scale.x - scale.y) < 1e-9 else {
                            throw NativeDWGError.notImplemented(
                                "Native DWG write of non-uniformly scaled arc")
                        }
                        let rotation = atan2(t.rawElements[4], t.rawElements[0])
                        baked = .arc(
                            center: applyTransform(t, c), radius: r * scale.x,
                            startAngle: s + rotation, endAngle: e + rotation, color: color)
                    case .text(let pos, let value, let height, let rotation,
                               let style, let ah, let av, let width, let color):
                        // Standalone texts carry placement in the entity
                        // transform (DXF import model); bake it back.
                        let scale = t.scale
                        let hScale = max(abs(scale.x), abs(scale.y), 1e-12)
                        baked = .text(
                            position: applyTransform(t, pos), text: value,
                            height: height * hScale,
                            rotation: rotation + atan2(t.rawElements[4], t.rawElements[0]),
                            style: style, alignH: ah, alignV: av,
                            mtextWidth: width.map { $0 * hScale }, color: color)
                    default:
                        throw NativeDWGError.notImplemented(
                            "Native DWG write of transformed primitive \(prim)")
                    }
                }
                var primXData = entity.xdata
                if case .text = baked, t != .identity {
                    // Width keys are entity-local drawing units; the
                    // baked prim is world-space, so scale them like the
                    // prim height/width above.
                    let scale = t.scale
                    let hScale = max(abs(scale.x), abs(scale.y), 1e-12)
                    if hScale != 1 {
                        if case .double(let w)? = primXData["dxf.mtextWidth"] {
                            primXData["dxf.mtextWidth"] = .double(w * hScale)
                        }
                        if case .double(let w)? = primXData["dxf.textFitWidth"] {
                            primXData["dxf.textFitWidth"] = .double(w * hScale)
                        }
                    }
                }
                out.append((common, writePrim(baked, common: common, textXData: primXData)))
            }
            return out
        }

        // Model / paper entities in view order.
        var modelWrites: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)] = []
        typealias PrimWrite = (DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)
        var paperWritesBySheet: [[PrimWrite]] = Array(
            repeating: [], count: paperPlans.count)
        struct TablePlan {
            var common: DWGEntityWriteCommon
            var data: DataTableData
            var origin: Vector3
            var sheetIndex: Int
            var transform: Transform3D
        }
        var tablePlans: [TablePlan] = []
        // sheetIndex below: -1 = model space, >= 0 = sheetViews index.
        var insertWrites: [(common: DWGEntityWriteCommon, blockKey: String, data: (point: Vector3, sx: Double, sy: Double, sz: Double, rot: Double), sheetIndex: Int, attribs: [(layerName: String, data: DWGAttribData)])] = []
        var dimensionsToWrite: [(common: DWGEntityWriteCommon, metadata: CADDimensionMetadata, blockID: UUID?, sheetIndex: Int)] = []
        var leadersToWrite: [(common: DWGEntityWriteCommon, data: CADLeaderData, sheetIndex: Int)] = []
        var sheetCounter = -1
        for view in views {
            let sheetIndex: Int
            if view.kind == .sheet {
                sheetCounter += 1
                sheetIndex = sheetCounter
            } else {
                sheetIndex = -1
            }
            let isPaper = sheetIndex >= 0
            for entity in view.document.entitiesView {
                // Projected sheet copies are regenerated from the
                // written VIEWPORTs on read; never bake them.
                if isPaper,
                   entity.xdata["dxf.viewport.projected"] == .bool(true) {
                    continue
                }
                if entity.arrayData != nil {
                    throw NativeDWGError.notImplemented(
                        "Native DWG write of array entities")
                }
                if let leaderBox = entity.leaderData {
                    var common = primCommon(layerID: entity.layerID)
                    common.handle = 0
                    common.entityMode = 2 // block-owned shorthand (owner via block header list)
                    common.lineWeightIndex = 29 // ByLayer, matching ODA-native records
                    leadersToWrite.append((
                        common: common, data: leaderBox.value, sheetIndex: sheetIndex))
                    continue
                }
                if let dimBox = entity.dimensionMetadata {
                    var common = primCommon(layerID: entity.layerID)
                    common.handle = 0
                    common.entityMode = 2 // block-owned shorthand (owner via block header list)
                    common.lineWeightIndex = 29 // ByLayer
                    dimensionsToWrite.append((
                        common: common, metadata: dimBox.value,
                        blockID: entity.blockID, sheetIndex: sheetIndex))
                    continue
                }
                if let blockID = entity.blockID,
                   let block = view.document.block(for: blockID) {
                    let m = entity.transform.rawElements
                    guard abs(m[2]) < 1e-9, abs(m[6]) < 1e-9,
                          abs(m[8]) < 1e-9, abs(m[9]) < 1e-9, m[10] > 0 else {
                        throw NativeDWGError.notImplemented(
                            "Native DWG write of INSERT with non-planar transform")
                    }
                    var common = primCommon(layerID: entity.layerID)
                    common.handle = 0
                    common.entityMode = 2 // block-owned shorthand (owner via block header list)
                    let insertPoint = Vector3(
                        x: entity.transform.position.x,
                        y: -entity.transform.position.y,
                        z: entity.transform.position.z)
                    let rotation = -atan2(m[4], m[0])
                    // ATTRIB rows in definition order, then orphaned
                    // values by tag (mirrors DXFExporter.writeInsert).
                    // Placement is block-space carried through the insert
                    // transform into DWG world coordinates.
                    var attribRows: [(layerName: String, data: DWGAttribData)] = []
                    let definedKeys = Set(block.attributeDefinitions.map(\.key))
                    var orderedAttribs: [(tag: String, value: CADAttributeValue, def: CADAttributeDefinition?)] = []
                    for def in block.attributeDefinitions {
                        guard let value = entity.attributeValues[def.key] else { continue }
                        orderedAttribs.append((tag: def.tag, value: value, def: def))
                    }
                    for key in entity.attributeValues.keys.sorted() where !definedKeys.contains(key) {
                        guard let value = entity.attributeValues[key] else { continue }
                        orderedAttribs.append((tag: key, value: value, def: nil))
                    }
                    let scale = entity.transform.scale
                    let heightScale = max(abs(scale.x), abs(scale.y), 1e-12)
                    for row in orderedAttribs {
                        let blockPos = row.value.position ?? row.def?.position ?? .zero
                        let worldPos = dwgPoint(entity.transform.transformPoint(blockPos))
                        let blockHeight = row.value.height ?? row.def?.height ?? 2.5
                        let worldRotation = entity.transform.rotation
                            + (row.value.rotation ?? row.def?.rotation ?? 0)
                        let text = DWGTextData(
                            insertionPoint: worldPos, alignmentPoint: worldPos,
                            height: blockHeight * heightScale,
                            rotation: -worldRotation, value: row.value.value,
                            horizontalAlignment: Int16(row.def?.alignH ?? 0),
                            verticalAlignment: Int16(row.def?.alignV ?? 0),
                            styleHandle: styleHandles[row.def?.style ?? "Standard"]
                                ?? styleHandles["Standard"] ?? 0)
                        attribRows.append((
                            layerName: row.def?.layerName ?? "0",
                            data: DWGAttribData(
                                tag: row.tag,
                                flags: UInt8(clamping: row.def?.flags ?? 0),
                                fieldLength: 0, text: text)))
                    }
                    insertWrites.append((
                        common, block.name.uppercased(),
                        (insertPoint, entity.transform.scale.x,
                         entity.transform.scale.y, entity.transform.scale.z, rotation),
                        sheetIndex, attribRows))
                } else {
                    // ACAD_TABLE entities carry their own canonical
                    // payload; they are resolved to handles after all
                    // blocks exist (display block + TABLESTYLE).
                    if let prims = entity.localGeometry,
                       let tablePrim = prims.first(where: {
                           if case .table = $0 { return true }
                           return false
                       }),
                       case .table(let tableData, let tableOrigin, _) = tablePrim {
                        if tableData.hasLinkedData {
                            throw NativeDWGError.notImplemented(
                                "Native DWG write of Excel data-linked tables")
                        }
                        var common = primCommon(layerID: entity.layerID)
                        common.handle = 0 // assigned with the block lists
                        tablePlans.append(TablePlan(
                            common: common, data: tableData,
                            origin: tableOrigin, sheetIndex: sheetIndex,
                            transform: entity.transform))
                        continue
                    }
                    let baked = try bakeEntity(entity)
                    if isPaper { paperWritesBySheet[sheetIndex].append(contentsOf: baked) }
                    else { modelWrites.append(contentsOf: baked) }
                }
            }
        }

        // User block geometry (prims already in block-local coordinates).
        var userBlockWrites: [String: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)]] = [:]
        // ATTDEF write slots per block, resolved to handles after
        // planEntities (MULTILEADER block attributes reference them).
        var attdefWriteSlots: [String: [(tag: String, index: Int)]] = [:]
        var attdefHandleByBlockTag: [String: UInt64] = [:]
        for key in blockOrder {
            guard let block = blocksByName[key] else { continue }
            var writes: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)] = []
            for (primIndex, prim) in block.geometry.enumerated() {
                guard isSupported(prim) else {
                    throw NativeDWGError.notImplemented(
                        "Native DWG write of block primitive \(prim)")
                }
                var common = DWGEntityWriteCommon(handle: 0)
                common.layerHandle = layerHandles["0"] ?? 0
                writes.append((common, writePrim(
                    prim, common: common,
                    textXData: block.primitiveXData[primIndex] ?? [:])))
            }
            // ATTDEF records after the block geometry, in authored
            // order (block space, Y-flipped like other block members).
            for def in block.attributeDefinitions {
                var common = DWGEntityWriteCommon(handle: 0)
                common.layerHandle = layerHandles[def.layerName ?? "0"]
                    ?? layerHandles["0"] ?? 0
                common.invisible = def.isInvisible
                let pos = dwgPoint(def.position)
                let data = DWGAttDefData(
                    tag: def.tag, prompt: def.prompt,
                    flags: UInt8(clamping: def.flags), fieldLength: 0,
                    text: DWGTextData(
                        insertionPoint: pos, alignmentPoint: pos,
                        height: def.height, rotation: -def.rotation,
                        value: def.defaultValue,
                        horizontalAlignment: Int16(def.alignH),
                        verticalAlignment: Int16(def.alignV),
                        styleHandle: styleHandles[def.style ?? "Standard"]
                            ?? styleHandles["Standard"] ?? 0))
                writes.append((common, { w, c in w.writeAttDef(common: c, data: data) }))
                attdefWriteSlots[key, default: []].append((def.key, writes.count - 1))
            }
            userBlockWrites[key] = writes
        }

        // Allocate handles in emission order: per block
        // [header already], begin, entities..., end.
        func planEntities(
            _ writes: inout [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)],
            owner: UInt64, mode: UInt8
        ) -> [UInt64] {
            var handles: [UInt64] = []
            for i in writes.indices {
                let h = alloc()
                writes[i].0.handle = h
                writes[i].0.ownerHandle = owner
                writes[i].0.entityMode = mode
                handles.append(h)
            }
            return handles
        }
        modelPlan.entityHandles = planEntities(&modelWrites, owner: modelPlan.headerHandle, mode: 0)
        modelPlan.endHandle = alloc()
        for i in paperPlans.indices {
            var writes = paperWritesBySheet[i]
            paperPlans[i].entityHandles = planEntities(
                &writes, owner: paperPlans[i].headerHandle, mode: 0)
            paperWritesBySheet[i] = writes
            paperPlans[i].endHandle = alloc()
        }
        // VIEWPORT entities per sheet (system first, then the
        // sheet document's stored floating definitions). Handles
        // join the paper block's owned-entity list; records use
        // entity mode 1 (paper, no owner) like AutoCAD output.
        struct ViewportWrite {
            var common: DWGEntityWriteCommon
            var center: Vector3
            var width: Double
            var height: Double
            var viewTarget: Vector3
            var twistAngle: Double
            var viewHeight: Double
            var viewCenter: DWGPoint2
            var frozenLayerHandles: [UInt64]
            var statusFlags: Int32
        }
        var viewportWritesBySheet: [[ViewportWrite]] = Array(
            repeating: [], count: paperPlans.count)
        var viewportHandlesBySheet: [[UInt64]] = Array(
            repeating: [], count: paperPlans.count)
        for (index, sheetView) in sheetViews.enumerated() {
            let doc = sheetView.document
            func frozenHandles(for viewport: DXFImporter.SheetViewport) -> [UInt64] {
                guard let deltas = doc.viewportLayerOverrides[viewport.stableID]
                else { return [] }
                return deltas.compactMap { key, delta -> UInt64? in
                    guard delta.frozen == true,
                          let uuid = UUID(uuidString: key),
                          let name = doc.allLayers.first(where: { $0.handle == uuid })?.name
                    else { return nil }
                    return layerHandles[name]
                }
            }
            // Same ZEPHYR_VP payload the DXF writer emits: stable
            // id, display-locked flag, and VPOVR records for the
            // non-frozen override deltas (frozen state itself is
            // also carried by the frozen-layer handle list).
            func viewportXDataStrings(
                for viewport: DXFImporter.SheetViewport
            ) -> [String] {
                var strings: [String] = []
                if !viewport.stableID.isEmpty {
                    strings.append("VPSTABLEID:" + viewport.stableID)
                }
                if viewport.isLocked {
                    strings.append("VPLOCKED:1")
                }
                if let deltas = doc.viewportLayerOverrides[viewport.stableID] {
                    var records: [String] = []
                    for (key, delta) in deltas {
                        guard !delta.isEmpty,
                              let uuid = UUID(uuidString: key),
                              let name = doc.allLayers
                                .first(where: { $0.handle == uuid })?.name
                        else { continue }
                        records.append("VPOVR:" + ViewportOverrideRecord.encode(
                            layerName: name, override: delta))
                    }
                    strings.append(contentsOf: records.sorted())
                }
                return strings
            }
            func makeViewport(
                center: Vector3, width: Double, height: Double,
                target: Vector3, twist: Double, viewHeight: Double,
                viewCenter: DWGPoint2, frozen: [UInt64], isOff: Bool,
                hasClip: Bool, xdataStrings: [String] = []
            ) {
                var common = DWGEntityWriteCommon(handle: alloc())
                common.entityMode = 1
                common.layerHandle = layerHandles["0"] ?? 0
                if zephyrVPAppIdH != 0 && !xdataStrings.isEmpty {
                    common.extendedData = DWGExtendedData(
                        appHandle: zephyrVPAppIdH, strings: xdataStrings)
                }
                // Status flags base matches AutoCAD/ODA output;
                // 0x20000 turns the viewport off, 0x10000 marks
                // non-rectangular clipping.
                var flags: Int32 = 557152
                if isOff { flags |= 0x20000 }
                if hasClip { flags |= 0x10000 }
                viewportWritesBySheet[index].append(ViewportWrite(
                    common: common, center: center, width: width, height: height,
                    viewTarget: target, twistAngle: twist, viewHeight: viewHeight,
                    viewCenter: viewCenter, frozenLayerHandles: frozen,
                    statusFlags: flags))
                viewportHandlesBySheet[index].append(common.handle)
                paperPlans[index].entityHandles.append(common.handle)
            }
            // System (overall) viewport first — the reader treats
            // the first viewport in layout order as ID 1.
            let paper = Self.paperSizeDWGUnits(for: doc)
            makeViewport(
                center: Vector3(x: paper.width / 2, y: paper.height / 2, z: 0),
                width: paper.width, height: paper.height,
                target: .zero, twist: 0, viewHeight: paper.height,
                viewCenter: DWGPoint2(0, 0), frozen: [], isOff: false,
                hasClip: false)
            for viewport in doc.storedViewportDefinitions {
                // SheetViewport stores DXF-space values verbatim
                // (paperCenterY/viewCenterY/viewTargetY are Y-up;
                // twist already radians) — write through unchanged.
                makeViewport(
                    center: Vector3(
                        x: viewport.paperCenterX, y: viewport.paperCenterY, z: 0),
                    width: viewport.paperWidth, height: viewport.paperHeight,
                    target: Vector3(
                        x: viewport.viewTargetX, y: viewport.viewTargetY, z: 0),
                    twist: viewport.twistAngle,
                    viewHeight: viewport.viewHeight,
                    viewCenter: DWGPoint2(
                        viewport.viewCenterX, viewport.viewCenterY),
                    frozen: frozenHandles(for: viewport),
                    isOff: viewport.status == 0,
                    hasClip: viewport.hasNonRectangularClip,
                    xdataStrings: viewportXDataStrings(for: viewport))
            }
        }
        blockPlans = [modelPlan] + paperPlans
        var insertHandlesByBlock: [String: [UInt64]] = [:]
        for key in blockOrder {
            var plan = BlockPlan(
                name: blocksByName[key]?.name ?? key,
                headerHandle: alloc(), beginHandle: alloc(), endHandle: 0,
                source: blocksByName[key])
            var writes = userBlockWrites[key] ?? []
            plan.entityHandles = planEntities(&writes, owner: plan.headerHandle, mode: 0)
            userBlockWrites[key] = writes
            for slot in attdefWriteSlots[key] ?? [] {
                attdefHandleByBlockTag["\(key)|\(slot.tag)"] = writes[slot.index].0.handle
            }
            plan.endHandle = alloc()
            blockPlans.append(plan)
        }
        // ACAD_TABLE entities: resolve styles, display blocks and
        // handles. TABLESTYLEs dedupe by parameter set; each table
        // gets an anonymous *Tn display block holding MTEXT for its
        // text cells (block cells live in the table record itself).
        struct ResolvedTable {
            var common: DWGEntityWriteCommon
            var data: DataTableData
            var insertPoint: Vector3
            var rotation: Double
            var scale: Double
            var styleHandle: UInt64
            var displayHandle: UInt64
            var textStyleHandle: UInt64
            var defaultAlignment: Int32
        }
        var resolvedTables: [(sheetIndex: Int, table: ResolvedTable)] = []
        let styleHandleByUpper = Dictionary(
            uniqueKeysWithValues: styleHandles.map { ($0.key.uppercased(), $0.value) })
        var blockHandleByUpper: [String: UInt64] = Dictionary(
            uniqueKeysWithValues: blockPlans.map { ($0.name.uppercased(), $0.headerHandle) })
        struct TableStyleKey: Hashable {
            var name: String
            var hMargin: Double
            var vMargin: Double
            var titleAlign: Int32
            var headerAlign: Int32
            var dataAlign: Int32
            var height: Double
            var textStyle: UInt64
        }
        var tableStyleHandleByKey: [TableStyleKey: UInt64] = [:]
        var cellStyleMapHandleByStyle: [UInt64: UInt64] = [:]
        var tableStyleDictEntries: [(name: String, handle: UInt64)] = []
        var tableStyleParamsByHandle: [UInt64: TableStyleKey] = [:]
        var displayCounter = 0
        func nextDisplayName() -> String {
            while true {
                displayCounter += 1
                let name = "*T\(displayCounter)"
                if blockHandleByUpper[name] == nil { return name }
            }
        }
        let tableStyleDictH: UInt64 = tablePlans.isEmpty ? 0 : alloc()
        for plan in tablePlans {
            let m = plan.transform.rawElements
            guard abs(m[2]) < 1e-9, abs(m[6]) < 1e-9,
                  abs(m[8]) < 1e-9, abs(m[9]) < 1e-9, m[10] > 0 else {
                throw NativeDWGError.notImplemented(
                    "Native DWG write of TABLE with non-planar transform")
            }
            let sx = plan.transform.scale.x, sy = plan.transform.scale.y
            guard abs(sx - sy) < 1e-9 else {
                throw NativeDWGError.notImplemented(
                    "Native DWG write of non-uniformly scaled table")
            }
            let data = plan.data
            let textStyleHandle = styleHandleByUpper[
                (data.textStyleName ?? "Standard").uppercased()]
                ?? styleHandles["Standard"] ?? 0
            let defaultAlignment = DWGObjectWriter.tableAlignmentCode(
                h: data.cellAlignment, v: .middle)
            let height = data.textHeight > 1e-9 ? data.textHeight : 1.5
            let hMargin = data.horizontalTextMargin ?? data.cellMargin
            let vMargin = data.verticalTextMargin ?? data.cellMargin
            let baseName = data.tableStyleName?.isEmpty == false
                ? data.tableStyleName! : "Standard"
            var styleName = baseName
            var styleKey = TableStyleKey(
                name: styleName.uppercased(), hMargin: hMargin, vMargin: vMargin,
                titleAlign: DWGObjectWriter.tableAlignmentCode(h: data.cellAlignment, v: .top),
                headerAlign: defaultAlignment, dataAlign: defaultAlignment,
                height: height, textStyle: textStyleHandle)
            if tableStyleHandleByKey[styleKey] == nil {
                var n = 1
                var candidate = baseName
                while tableStyleDictEntries.contains(where: {
                    $0.name.caseInsensitiveCompare(candidate) == .orderedSame
                }) {
                    n += 1
                    candidate = "\(baseName) \(n)"
                }
                styleName = candidate
                styleKey.name = styleName.uppercased()
            }
            let styleHandle: UInt64
            if let existing = tableStyleHandleByKey[styleKey] {
                styleHandle = existing
            } else {
                styleHandle = alloc()
                let mapHandle = alloc()
                tableStyleHandleByKey[styleKey] = styleHandle
                cellStyleMapHandleByStyle[styleHandle] = mapHandle
                tableStyleDictEntries.append((name: styleName, handle: styleHandle))
                tableStyleParamsByHandle[styleHandle] = styleKey
            }
            // Display block with one MTEXT per text cell.
            let displayName = nextDisplayName()
            let displayHeaderH = alloc()
            let displayBeginH = alloc()
            blockHandleByUpper[displayName.uppercased()] = displayHeaderH
            var displayWrites: [PrimWrite] = []
            let layout = DataTableTessellator.layout(data: data, origin: .zero)
            for r in 0..<data.rows.count {
                for c in 0..<data.columns.count {
                    let columnID = data.columns[c].id
                    guard let cell = data.rows[r].cells.first(where: { $0.columnID == columnID }),
                          cell.blockContent == nil else { continue }
                    let text: String
                    if let cached = cell.cachedDisplayText, !cached.isEmpty {
                        text = cached
                    } else if let formula = cell.formulaExpression, !formula.isEmpty {
                        text = formula
                    } else {
                        switch cell.value {
                        case .string(let v): text = v
                        case .number(let v): text = String(format: "%g", v)
                        case .integer(let v): text = String(v)
                        case .boolean(let v): text = v ? "true" : "false"
                        case .empty: text = ""
                        }
                    }
                    guard !text.isEmpty else { continue }
                    guard let rect = DataTableTessellator.cellRect(
                        data: data, layout: layout,
                        row: r, column: c, expandMerged: true) else { continue }
                    var mCommon = DWGEntityWriteCommon(handle: 0)
                    mCommon.layerHandle = plan.common.layerHandle
                    let cellStyleH = cell.textStyleName.flatMap {
                        styleHandleByUpper[$0.uppercased()]
                    } ?? textStyleHandle
                    let mtext = DWGMTextData(
                        insertionPoint: Vector3(
                            x: rect.minX, y: rect.maxY, z: 0),
                        xDirection: Vector3(x: 1, y: 0, z: 0),
                        rectangleWidth: max(0.001, rect.maxX - rect.minX),
                        height: cell.textHeight ?? height,
                        attachmentPoint: 1, value: text,
                        styleHandle: cellStyleH)
                    displayWrites.append((mCommon, { w, common in
                        w.writeMText(common: common, mtext: mtext)
                    }))
                }
            }
            var displayPlan = BlockPlan(
                name: displayName, headerHandle: displayHeaderH,
                beginHandle: displayBeginH, endHandle: 0, source: nil)
            displayPlan.entityHandles = planEntities(
                &displayWrites, owner: displayHeaderH, mode: 0)
            displayPlan.endHandle = alloc()
            blockPlans.append(displayPlan)
            // Reuse the user-block emission path: display plans take
            // the else branch keyed by uppercased block name.
            userBlockWrites[displayName.uppercased()] = displayWrites
            var common = plan.common
            common.handle = alloc()
            common.ownerHandle = ownerHandle(forSheet: plan.sheetIndex)
            common.entityMode = 0
            if plan.sheetIndex >= 0 {
                blockPlans[1 + plan.sheetIndex].entityHandles.append(common.handle)
            } else {
                blockPlans[0].entityHandles.append(common.handle)
            }
            insertHandlesByBlock[displayName.uppercased(), default: []].append(common.handle)
            let rotation = -atan2(m[4], m[0])
            let scale = abs(sx) < 1e-12 ? 1 : sx
            resolvedTables.append((plan.sheetIndex, ResolvedTable(
                common: common, data: data,
                insertPoint: dwgPoint(applyTransform(plan.transform, plan.origin)),
                rotation: rotation, scale: scale == 1 ? 1 : scale,
                styleHandle: styleHandle, displayHandle: displayHeaderH,
                textStyleHandle: textStyleHandle,
                defaultAlignment: defaultAlignment)))
        }
        // Inserts live in model/paper lists; allocate after blocks so their
        // handles exist for block-header insert lists. They are written as
        // extra entities appended to model/paper streams below.
        var insertPlan: [(common: DWGEntityWriteCommon, blockKey: String, point: Vector3, sx: Double, sy: Double, sz: Double, rot: Double, sheetIndex: Int, attribs: [(common: DWGEntityWriteCommon, data: DWGAttribData)], seqEndHandle: UInt64)] = []
        for insert in insertWrites {
            var common = insert.common
            common.handle = alloc()
            common.ownerHandle = ownerHandle(forSheet: insert.sheetIndex)
            insertHandlesByBlock[insert.blockKey, default: []].append(common.handle)
            // ATTRIB children are owned by the INSERT (not the block
            // header list): allocate after the insert, then the SEQEND.
            var plannedAttribs: [(common: DWGEntityWriteCommon, data: DWGAttribData)] = []
            for row in insert.attribs {
                var aCommon = DWGEntityWriteCommon(handle: alloc())
                aCommon.ownerHandle = common.handle
                aCommon.entityMode = 0
                aCommon.layerHandle = layerHandles[row.layerName]
                    ?? layerHandles["0"] ?? 0
                aCommon.lineWeightIndex = 29 // ByLayer, matching ODA-native records
                plannedAttribs.append((aCommon, row.data))
            }
            let seqEndHandle: UInt64 = plannedAttribs.isEmpty ? 0 : alloc()
            insertPlan.append((
                common, insert.blockKey, insert.data.point,
                insert.data.sx, insert.data.sy, insert.data.sz, insert.data.rot,
                insert.sheetIndex, plannedAttribs, seqEndHandle))
        }
        var dimensionPlan: [(common: DWGEntityWriteCommon, typeCode: Int16, data: DWGDimensionData, sheetIndex: Int)] = []
        for dimension in dimensionsToWrite {
            let metadata = dimension.metadata
            let typeCode: Int16
            var data = DWGDimensionData(
                textMiddlePoint: dwgPoint(metadata.textMidpoint),
                flagsByte: metadata.flags & 128 != 0 ? 0x40 : 0,
                text: metadata.textOverride ?? "",
                textRotation: -(metadata.textRotationAngle ?? 0),
                actualMeasurement: metadata.measurement,
                dimstyleHandle: dimStyleEntryH,
                blockHandle: 0,
                definition: dwgPoint(metadata.defPoint),
                first: dwgPoint(metadata.defPoint2),
                second: dwgPoint(metadata.defPoint3 ?? .zero),
                vertex: dwgPoint(metadata.defPoint4 ?? .zero),
                arcPoint: dwgPoint(metadata.defPoint5 ?? .zero),
                leaderLength: 0,
                rotation: -metadata.rotationAngle,
                extLineRotation: 0,
                isOrdinateX: metadata.flags & 64 != 0)
            switch metadata.type {
            case .linearOrRotated: typeCode = 21
            case .aligned: typeCode = 22
            case .angular: typeCode = 24
            case .angular3Point: typeCode = 23
            case .diameter:
                typeCode = 26
                data.vertex = dwgPoint(metadata.defPoint)
                data.definition = dwgPoint(metadata.defPoint2)
            case .radius:
                typeCode = 25
                data.definition = dwgPoint(metadata.defPoint)
                data.vertex = dwgPoint(metadata.defPoint2)
            case .ordinate: typeCode = 20
            case .arcLength, .jogged:
                throw NativeDWGError.notImplemented(
                    "Native DWG write of arc-length/jogged dimensions (class-based types)")
            }
            if let blockID = dimension.blockID,
               let plan = blockPlans.first(where: { $0.source?.handle == blockID }) {
                data.blockHandle = plan.headerHandle
            }
            var common = dimension.common
            common.handle = alloc()
            common.ownerHandle = ownerHandle(forSheet: dimension.sheetIndex)
            dimensionPlan.append((common, typeCode, data, dimension.sheetIndex))
        }
        var leaderPlan: [(common: DWGEntityWriteCommon, data: DWGEntityDecoders.DWGLeaderData,
                          annotation: (common: DWGEntityWriteCommon, mtext: DWGMTextData)?,
                          blockAnnotation: (common: DWGEntityWriteCommon, blockKey: String,
                                            point: Vector3, scale: Double, rotation: Double)?,
                          sheetIndex: Int)] = []
        // MULTILEADER routing mirrors DXFWriterBridge: legacy
        // single-branch leaders write as LEADER; everything else
        // writes as MULTILEADER where the format has it (AC1021+).
        let supportsMultiLeader = target.dxfVersionRaw >= "AC1021"
        var multiLeaderPlan: [(common: DWGEntityWriteCommon,
                               data: DWGEntityDecoders.DWGMultiLeaderData,
                               sheetIndex: Int)] = []
        func planMultiLeader(
            _ leader: (common: DWGEntityWriteCommon, data: CADLeaderData, sheetIndex: Int)
        ) throws {
            let cad = leader.data
            guard supportsMultiLeader else {
                throw NativeDWGError.notImplemented(
                    "Native DWG write of multileaders below R2007 (AC1021)")
            }
            guard !cad.branches.isEmpty,
                  cad.branches.allSatisfy({ $0.vertices.count >= 2 }) else {
                throw NativeDWGError.notImplemented(
                    "Native DWG write of multileader without branch vertices")
            }
            let style = cad.styleOverrides ?? CADLeaderStyle(name: cad.styleName)
            var d = DWGEntityDecoders.DWGMultiLeaderData()
            let contentBase = cad.contentBasePosition ?? cad.contentPosition
            d.roots = cad.branches.enumerated().map { i, branch in
                var root = DWGEntityDecoders.DWGMultiLeaderData.Root()
                root.connectionPoint = dwgPoint(branch.vertices.last ?? cad.contentPosition)
                root.direction = dwgPoint(branch.doglegDirection ?? Vector3(
                    x: cad.contentPosition.x >= (branch.vertices.last?.x ?? 0) ? 1 : -1,
                    y: 0, z: 0))
                root.leaderIndex = Int32(branch.leaderLineIndex ?? i)
                root.landingDistance = branch.doglegLength ?? style.doglegLength
                var line = DWGEntityDecoders.DWGMultiLeaderData.Line()
                line.points = branch.vertices.map { dwgPoint($0) }
                line.index = Int32(branch.leaderLineIndex ?? i)
                line.arrowheadSize = style.arrowSize
                root.lines = [line]
                return root
            }
            d.contentBasePoint = dwgPoint(contentBase)
            d.contextTextHeight = style.textHeight
            d.contextArrowheadSize = style.arrowSize
            d.landingGap = style.contentGap
            d.basePoint = dwgPoint(contentBase)
            d.baseDirection = dwgPoint(
                cad.textDirection ?? Vector3(x: 1, y: 0, z: 0))
            let textStyleHandle = styleHandles[style.textStyleName]
                ?? styleHandles["Standard"] ?? 0
            switch cad.contentType {
            case .none:
                d.contentType = 0
            case .mtext:
                d.contentType = 2
                d.hasText = true
                d.text = (cad.sourceText ?? cad.text)
                    .replacingOccurrences(of: "\n", with: "\\P")
                d.contextTextStyleHandle = textStyleHandle
                d.textLocation = dwgPoint(cad.contentPosition)
                d.textDirection = dwgPoint(cad.textDirection ?? Vector3(
                    x: cos(cad.contentRotation), y: sin(cad.contentRotation), z: 0))
                d.textRotation = -cad.contentRotation
                d.textWidth = cad.textWidth ?? 0
                d.contextTextAttachmentPoint = Int16(cad.textAttachmentPoint ?? 1)
                d.textFlowDirection = Int16(cad.textFlowDirection ?? 5)
            case .block:
                d.contentType = 1
                let names = cad.collectedBlockNames.isEmpty
                    ? cad.blockName.map { [$0] } ?? []
                    : cad.collectedBlockNames
                guard names.count == 1, let name = names.first,
                      let plan = blockPlans.first(where: {
                          $0.name.caseInsensitiveCompare(name) == .orderedSame
                      }) else {
                    throw NativeDWGError.notImplemented(
                        "Native DWG write of multileader with unresolved or multiple content blocks")
                }
                d.hasBlock = true
                d.contextBlockHandle = plan.headerHandle
                d.blockContentHandle = plan.headerHandle
                d.blockLocation = dwgPoint(cad.contentPosition)
                let s = style.blockScale
                d.contextBlockScale = Vector3(x: s, y: s, z: s)
                d.blockScale = d.contextBlockScale
                d.contextBlockRotation = -(style.blockRotation + cad.contentRotation)
                d.blockRotation = -style.blockRotation
                let blockKey = name.uppercased()
                d.blockAttributes = (cad.blockAttributes ?? []).compactMap { attr in
                    guard let defHandle =
                        attdefHandleByBlockTag["\(blockKey)|\(attr.tag.uppercased())"]
                    else { return nil }
                    return DWGEntityDecoders.DWGMultiLeaderData.BlockAttribute(
                        definitionHandle: defHandle,
                        text: attr.text.replacingOccurrences(of: "\n", with: "\\P"),
                        index: Int16(attr.index), width: attr.width)
                }
            }
            d.pathType = switch style.pathType {
            case .none: 0
            case .spline: 2
            case .straight: 1
            }
            d.enableLanding = style.landingEnabled
            d.enableDogleg = style.doglegEnabled
            d.doglegLength = style.doglegLength
            d.arrowheadSize = style.arrowSize
            d.textStyleHandle = textStyleHandle
            d.leftAttachment = Int16(style.leftAttachment?.rawValue ?? 1)
            d.rightAttachment = Int16(style.rightAttachment?.rawValue ?? 1)
            d.contextLeftAttachment = d.leftAttachment
            d.contextRightAttachment = d.rightAttachment
            d.textAngleType = Int16(style.textAngleType?.rawValue ?? 0)
            d.textAlignment = Int16(style.textAlignment?.rawValue ?? 0)
            d.contextTextAlignment = d.textAlignment
            d.textFrame = style.textFrameEnabled
            d.textDirectionNegative = cad.textDirectionNegative ?? false
            d.textAttachmentPoint = Int16(cad.textAttachmentPoint ?? 1)
            d.textAttachmentDirection = Int16(style.textAttachmentDirection?.rawValue ?? 0)
            d.bottomAttachment = Int16(style.bottomAttachment?.rawValue ?? 9)
            d.topAttachment = Int16(style.topAttachment?.rawValue ?? 9)
            d.contextBottomAttachment = d.bottomAttachment
            d.contextTopAttachment = d.topAttachment
            d.extendLeaderToText = style.extendLeaderToText ?? false
            var common = leader.common
            common.handle = alloc()
            common.ownerHandle = ownerHandle(forSheet: leader.sheetIndex)
            multiLeaderPlan.append((common, d, leader.sheetIndex))
        }

        for leader in leadersToWrite {
            let cad = leader.data
            if cad.branches.count != 1 || (!cad.isLegacyLeader && supportsMultiLeader) {
                try planMultiLeader(leader)
                continue
            }
            guard let branch = cad.branches.first,
                  branch.vertices.count >= 2 else {
                throw NativeDWGError.notImplemented(
                    "Native DWG write of multi-branch leaders")
            }
            var annotation: (common: DWGEntityWriteCommon, mtext: DWGMTextData)?
            var blockAnnotation: (common: DWGEntityWriteCommon, blockKey: String,
                                  point: Vector3, scale: Double, rotation: Double)?
            var annotationHandle: UInt64 = 0
            if cad.contentType == .block {
                // Legacy LEADER with block annotation: an INSERT of the
                // content block, referenced by handle (annotation
                // type 2), emitted just before the leader like the
                // MTEXT annotation (mirrors DXFWriterBridge).
                let names = cad.collectedBlockNames.isEmpty
                    ? cad.blockName.map { [$0] } ?? []
                    : cad.collectedBlockNames
                guard names.count == 1, let name = names.first,
                      blockPlans.contains(where: {
                          $0.name.caseInsensitiveCompare(name) == .orderedSame
                      }) else {
                    throw NativeDWGError.notImplemented(
                        "Native DWG write of leader with unresolved or multiple content blocks")
                }
                var aCommon = leader.common
                aCommon.handle = alloc()
                aCommon.ownerHandle = ownerHandle(forSheet: leader.sheetIndex)
                annotationHandle = aCommon.handle
                insertHandlesByBlock[name.uppercased(), default: []].append(aCommon.handle)
                let style = cad.styleOverrides
                blockAnnotation = (
                    aCommon, name.uppercased(), dwgPoint(cad.contentPosition),
                    style?.blockScale ?? 1,
                    -((style?.blockRotation ?? 0) + cad.contentRotation))
            } else if !cad.text.isEmpty {
                var aCommon = leader.common
                aCommon.handle = alloc()
                aCommon.ownerHandle = ownerHandle(forSheet: leader.sheetIndex)
                annotationHandle = aCommon.handle
                let rotation = cad.contentRotation
                annotation = (aCommon, DWGMTextData(
                    insertionPoint: dwgPoint(cad.contentPosition),
                    xDirection: Vector3(x: cos(-rotation), y: sin(-rotation), z: 0),
                    // ODA audits out zero-width MTEXT (and then the leader
                    // that annotates it); acadrust defaults to width 10.
                    rectangleWidth: (cad.textWidth ?? 0) > 0 ? cad.textWidth! : 10,
                    height: cad.styleOverrides?.textHeight ?? 2.5,
                    attachmentPoint: 1,
                    value: cad.text.replacingOccurrences(of: "\n", with: "\\P"),
                    styleHandle: styleHandles[cad.styleOverrides?.textStyleName ?? "Standard"]
                        ?? styleHandles["Standard"] ?? 0))
            }
            var common = leader.common
            common.handle = alloc()
            common.ownerHandle = ownerHandle(forSheet: leader.sheetIndex)
            var data = DWGEntityDecoders.DWGLeaderData()
            data.annotationType = cad.contentType == .block
                ? 2 : (annotationHandle == 0 ? 3 : 0)
            data.pathType = cad.styleOverrides?.pathType == .spline ? 1 : 0
            data.vertices = branch.vertices.map { dwgPoint($0) }
            data.origin = data.vertices.first ?? .zero
            if let dir = branch.doglegDirection {
                data.horizontalDirection = dwgPoint(dir)
            }
            data.textHeight = cad.styleOverrides?.textHeight ?? 2.5
            data.textWidth = cad.textWidth ?? 0
            data.arrowheadOn = cad.styleOverrides?.arrowEnabled ?? true
            data.annotationHandle = annotationHandle
            data.dimstyleHandle = dimStyleEntryH
            leaderPlan.append((common, data, annotation, blockAnnotation, leader.sheetIndex))
        }
        // Dimensions, leaders (+ annotation MTEXTs) and inserts use the
        // block-owned entity-mode shorthand, which carries no owner handle
        // in the record: the block header's owned-entity list (R2004+) and
        // first/last + prev/next chain (pre-2004) are their only link to a
        // space. Register them in emission order or ODA purges them as
        // orphans on rewrite.
        for index in blockPlans.indices where blockPlans[index].isModel || blockPlans[index].isPaper {
            let planSheetIndex = blockPlans[index].sheetIndex
            for dimension in dimensionPlan where dimension.sheetIndex == planSheetIndex {
                blockPlans[index].entityHandles.append(dimension.common.handle)
            }
            for leader in leaderPlan where leader.sheetIndex == planSheetIndex {
                if let annotation = leader.annotation {
                    blockPlans[index].entityHandles.append(annotation.common.handle)
                }
                if let blockAnnotation = leader.blockAnnotation {
                    blockPlans[index].entityHandles.append(blockAnnotation.common.handle)
                }
                blockPlans[index].entityHandles.append(leader.common.handle)
            }
            for ml in multiLeaderPlan where ml.sheetIndex == planSheetIndex {
                blockPlans[index].entityHandles.append(ml.common.handle)
            }
            for insert in insertPlan where insert.sheetIndex == planSheetIndex {
                blockPlans[index].entityHandles.append(insert.common.handle)
            }
        }
        let handseed = nextHandle

        // MARK: Write objects
        var extMin = Vector3(x: 1e20, y: 1e20, z: 1e20)
        var extMax = Vector3(x: -1e20, y: -1e20, z: -1e20)
        for entity in views.flatMap({ $0.document.entitiesView }) {
            if let bb = entity.worldBoundingBox {
                extMin = Vector3(
                    x: min(extMin.x, bb.min.x), y: min(extMin.y, -bb.max.y), z: min(extMin.z, bb.min.z))
                extMax = Vector3(
                    x: max(extMax.x, bb.max.x), y: max(extMax.y, -bb.min.y), z: max(extMax.z, bb.max.z))
            }
        }

        let writer = DWGObjectWriter(tier: target.tier, dxfVersionRaw: target.dxfVersionRaw)
        let layerEntryHandles = sortedLayerNames.map { layerHandles[$0]! }
        let styleEntryHandles = textStylesByName.keys.sorted().map { styleHandles[$0]! }
        let regularBlockHandles = blockPlans
            .dropFirst(1 + paperPlans.count).map(\.headerHandle)

        writer.writeBlockControl(
            handle: blockControlH, regular: regularBlockHandles,
            modelSpace: modelPlan.headerHandle, paperSpace: paperPlans[0].headerHandle)
        writer.writeTableControl(typeCode: DWGObjectType.layerControl, handle: layerControlH, entries: layerEntryHandles)
        writer.writeTableControl(typeCode: DWGObjectType.styleControl, handle: styleControlH, entries: styleEntryHandles)
        do { // linetype control (ByBlock/ByLayer excluded from count)
            writer.writeCommonNonEntityData(typeCode: DWGObjectType.ltypeControl, handle: ltypeControlH, ownerHandle: 0)
            let regular = linetypeNames.filter {
                $0.caseInsensitiveCompare("ByBlock") != .orderedSame
                    && $0.caseInsensitiveCompare("ByLayer") != .orderedSame
            }
            writer.writer.writeBitLong(Int32(regular.count))
            for name in regular {
                writer.writer.writeHandle(refType: .softOwnership, handle: linetypeHandles[name.uppercased()]!)
            }
            writer.writer.writeHandle(refType: .hardOwnership, handle: linetypeHandles["BYBLOCK"]!)
            writer.writer.writeHandle(refType: .hardOwnership, handle: linetypeHandles["BYLAYER"]!)
            writer.registerObject(handle: ltypeControlH)
        }
        writer.writeTableControl(typeCode: DWGObjectType.viewControl, handle: viewControlH, entries: [])
        writer.writeTableControl(typeCode: DWGObjectType.ucsControl, handle: ucsControlH, entries: [])
        writer.writeTableControl(typeCode: DWGObjectType.vportControl, handle: vportControlH, entries: [vportEntryH])
        writer.writeTableControl(
            typeCode: DWGObjectType.appidControl, handle: appidControlH,
            entries: [acadAppIdH] + (zephyrVPAppIdH != 0 ? [zephyrVPAppIdH] : []))
        writer.writeDimStyleControl(handle: dimstyleControlH, entries: [dimStyleEntryH])
        if target == .ac1015 {
            writer.writeVPEntHdrControl(handle: vpentControlH, entries: [])
        }

        for name in sortedLayerNames {
            guard let layer = layersByName[name] else { continue }
            var data = DWGLayerData(
                name: layer.name, frozen: layer.isFrozen, off: !layer.isVisible,
                frozenInNewVP: layer.freezeInNewViewports, locked: layer.isLocked,
                plottable: layer.isPlottable, lineWeightIndex: lineWeightIndex(layer.lineWeight),
                color: .rgb(r: layer.color.r, g: layer.color.g, b: layer.color.b),
                linetypeHandle: linetypeHandles[layer.lineType.uppercased()] ?? linetypeHandles["CONTINUOUS"]!)
            data.color = layerColorValue(layer)
            writer.writeLayer(handle: layerHandles[name]!, owner: layerControlH, layer: data)
        }
        for name in textStylesByName.keys.sorted() {
            guard let style = textStylesByName[name] else { continue }
            writer.writeTextStyleEntry(
                handle: styleHandles[name]!, owner: styleControlH,
                style: DWGTextStyleData(
                    name: style.name, fontFile: style.fontFile, bigFontFile: style.bigFontFile,
                    height: style.fixedHeight,
                    widthFactor: style.widthFactor == 0 ? 1 : style.widthFactor,
                    obliqueAngle: style.obliqueAngle * .pi / 180.0))
        }
        for name in linetypeNames {
            writer.writeLineTypeEntry(
                handle: linetypeHandles[name.uppercased()]!,
                owner: ltypeControlH, name: name,
                pattern: firstDoc.linetypePatterns[name.uppercased()]
                    ?? firstDoc.linetypePatterns[name] ?? [])
        }
        writer.writeAppIdEntry(handle: acadAppIdH, owner: appidControlH, name: "ACAD")
        if zephyrVPAppIdH != 0 {
            writer.writeAppIdEntry(
                handle: zephyrVPAppIdH, owner: appidControlH, name: "ZEPHYR_VP")
        }
        writer.writeDimStyleEntry(
            handle: dimStyleEntryH, owner: dimstyleControlH,
            name: "Standard", textStyleHandle: styleHandles["Standard"] ?? 0)
        writer.writeVPortEntry(handle: vportEntryH, owner: vportControlH)
        // TABLESTYLE + CELLSTYLEMAP objects for native tables
        // (R2010+ modern form, older targets legacy form).
        let isModernTableTarget = target.tier == .ac24
        if !tableStyleDictEntries.isEmpty {
            for entry in tableStyleDictEntries {
                guard let params = tableStyleParamsByHandle[entry.handle],
                      let mapHandle = cellStyleMapHandleByStyle[entry.handle]
                else { continue }
                if isModernTableTarget {
                    writer.writeTableStyleModern(
                        handle: entry.handle, owner: tableStyleDictH, name: entry.name,
                        verticalMargin: params.vMargin, horizontalMargin: params.hMargin,
                        titleAlignment: params.titleAlign, titleHeight: params.height,
                        headerAlignment: params.headerAlign, headerHeight: params.height,
                        dataAlignment: params.dataAlign, dataHeight: params.height,
                        textStyleHandle: params.textStyle,
                        cellStyleMapHandle: 0)
                } else {
                    writer.writeTableStyleLegacy(
                        handle: entry.handle, owner: tableStyleDictH, name: entry.name,
                        verticalMargin: params.vMargin, horizontalMargin: params.hMargin,
                        titleSuppressed: false, headerSuppressed: false,
                        dataAlignment: params.dataAlign, dataHeight: params.height,
                        titleAlignment: params.titleAlign, titleHeight: params.height,
                        headerAlignment: params.headerAlign, headerHeight: params.height,
                        textStyleHandle: params.textStyle)
                }
            }
        }

        let blockUUIDByPlanName: [String: UInt64] = Dictionary(
            uniqueKeysWithValues: blockPlans.map { ($0.name.uppercased(), $0.headerHandle) })
        for plan in blockPlans {
            let layoutHandle: UInt64 = plan.isModel
                ? modelLayoutH
                : (plan.isPaper ? sheetLayoutHandles[plan.sheetIndex] : 0)
            writer.writeBlockHeader(
                handle: plan.headerHandle, owner: blockControlH, name: plan.name,
                blockEntityHandle: plan.beginHandle, blockEndHandle: plan.endHandle,
                entityHandles: plan.entityHandles,
                insertHandles: insertHandlesByBlock[plan.name.uppercased()] ?? [],
                layoutHandle: layoutHandle,
                hasAttributes: !(plan.source?.attributeDefinitions.isEmpty ?? true))
            var beginCommon = DWGEntityWriteCommon(handle: plan.beginHandle)
            beginCommon.ownerHandle = plan.headerHandle
            beginCommon.entityMode = 0
            beginCommon.layerHandle = layerHandles["0"] ?? 0
            writer.prevHandle = 0
            writer.nextHandle = 0
            writer.writeBlockBegin(common: beginCommon, name: plan.name)
            let writes: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)]
            if plan.isModel { writes = modelWrites }
            else if plan.isPaper { writes = paperWritesBySheet[plan.sheetIndex] }
            else { writes = userBlockWrites[plan.name.uppercased()] ?? [] }
            // Pre-2004 entity chain: neighbours in the block's full
            // emission order (writes, dimensions, leaders, inserts).
            func setChain(_ handle: UInt64) {
                guard let i = plan.entityHandles.firstIndex(of: handle) else {
                    writer.prevHandle = 0
                    writer.nextHandle = 0
                    return
                }
                writer.prevHandle = i > 0 ? plan.entityHandles[i - 1] : 0
                writer.nextHandle = i + 1 < plan.entityHandles.count
                    ? plan.entityHandles[i + 1] : 0
            }
            for entry in writes {
                setChain(entry.0.handle)
                entry.1(writer, entry.0)
            }
            if plan.isModel || plan.isPaper {
                for dimension in dimensionPlan where dimension.sheetIndex == plan.sheetIndex {
                    setChain(dimension.common.handle)
                    writer.writeDimension(
                        common: dimension.common, typeCode: dimension.typeCode,
                        data: dimension.data)
                }
            }
            if plan.isModel || plan.isPaper {
                for leader in leaderPlan where leader.sheetIndex == plan.sheetIndex {
                    if let annotation = leader.annotation {
                        setChain(annotation.common.handle)
                        writer.writeMText(common: annotation.common, mtext: annotation.mtext)
                    }
                    if let blockAnnotation = leader.blockAnnotation,
                       let blockHandle = blockUUIDByPlanName[blockAnnotation.blockKey] {
                        setChain(blockAnnotation.common.handle)
                        writer.writeInsert(
                            common: blockAnnotation.common,
                            insertPoint: blockAnnotation.point,
                            xScale: blockAnnotation.scale,
                            yScale: blockAnnotation.scale,
                            zScale: blockAnnotation.scale,
                            rotation: blockAnnotation.rotation,
                            blockHandle: blockHandle)
                    }
                    setChain(leader.common.handle)
                    writer.writeLeader(common: leader.common, leader: leader.data)
                }
            }
            if plan.isModel || plan.isPaper {
                for ml in multiLeaderPlan where ml.sheetIndex == plan.sheetIndex {
                    setChain(ml.common.handle)
                    writer.writeMultiLeader(
                        common: ml.common, leader: ml.data,
                        byBlockLinetypeHandle: linetypeHandles["BYBLOCK"] ?? 0)
                }
            }
            // Inserts owned by this space.
            if plan.isModel || plan.isPaper {
                for insert in insertPlan where insert.sheetIndex == plan.sheetIndex {
                    guard let blockHandle = blockUUIDByPlanName[insert.blockKey] else { continue }
                    setChain(insert.common.handle)
                    writer.writeInsert(
                        common: insert.common, insertPoint: insert.point,
                        xScale: insert.sx, yScale: insert.sy, zScale: insert.sz,
                        rotation: insert.rot, blockHandle: blockHandle,
                        attribs: insert.attribs, seqEndHandle: insert.seqEndHandle)
                }
            }
            // VIEWPORT entities of this sheet.
            if plan.isPaper {
                for viewport in viewportWritesBySheet[plan.sheetIndex] {
                    setChain(viewport.common.handle)
                    writer.writeViewport(
                        common: viewport.common, center: viewport.center,
                        width: viewport.width, height: viewport.height,
                        viewTarget: viewport.viewTarget,
                        twistAngle: viewport.twistAngle,
                        viewHeight: viewport.viewHeight,
                        viewCenter: viewport.viewCenter,
                        frozenLayerHandles: viewport.frozenLayerHandles,
                        statusFlags: viewport.statusFlags)
                }
            }
            // ACAD_TABLE entities of this block.
            for entry in resolvedTables where entry.sheetIndex == plan.sheetIndex {
                let table = entry.table
                setChain(table.common.handle)
                let data = table.data
                let columnWidths = data.columns.map {
                    $0.width > 0 ? $0.width : data.defaultColumnWidth
                }
                if isModernTableTarget {
                    try writer.writeTableModern(
                        common: table.common,
                        insertPoint: table.insertPoint,
                        blockHandle: table.displayHandle,
                        styleHandle: table.styleHandle,
                        rotation: table.rotation, scale: table.scale,
                        columns: data.columns, rows: data.rows,
                        rowHeights: data.rowHeights,
                        textStyleHandle: table.textStyleHandle,
                        textStyleHandleByName: styleHandleByUpper,
                        defaultAlignment: table.defaultAlignment,
                        defaultHeight: data.textHeight,
                        breakSettings: data.breakSettings,
                        blockHandleByName: blockHandleByUpper,
                        attdefHandleByBlockTag: attdefHandleByBlockTag)
                } else {
                    try writer.writeTableLegacy(
                        common: table.common,
                        insertPoint: table.insertPoint,
                        blockHandle: table.displayHandle,
                        styleHandle: table.styleHandle,
                        columns: data.columns, rows: data.rows,
                        rowHeights: data.rowHeights,
                        columnWidths: columnWidths,
                        textStyleHandle: table.textStyleHandle,
                        textStyleHandleByName: styleHandleByUpper,
                        defaultAlignment: table.defaultAlignment,
                        defaultHeight: data.textHeight,
                        horizontalMargin: data.horizontalTextMargin,
                        verticalMargin: data.verticalTextMargin,
                        breakSettings: data.breakSettings,
                        blockHandleByName: blockHandleByUpper,
                        attdefHandleByBlockTag: attdefHandleByBlockTag)
                }
            }
            var endCommon = DWGEntityWriteCommon(handle: plan.endHandle)
            endCommon.ownerHandle = plan.headerHandle
            endCommon.entityMode = 0
            endCommon.layerHandle = layerHandles["0"] ?? 0
            writer.prevHandle = 0
            writer.nextHandle = 0
            writer.writeBlockEnd(common: endCommon)
        }

        // MARK: Named-objects tree + layouts (ODA requires these)
        writer.writePlaceholder(handle: placeholderH, owner: plotStyleNameDictH)
        writer.writeDictionary(handle: groupDictH, owner: rootDictH, entries: [])
        writer.writeDictionary(handle: mlineDictH, owner: rootDictH, entries: [])
        var layoutDictEntries: [(name: String, handle: UInt64)] = [
            ("Model", modelLayoutH)
        ]
        for (index, sheetView) in sheetViews.enumerated() {
            layoutDictEntries.append((sheetView.name, sheetLayoutHandles[index]))
        }
        if sheetViews.isEmpty {
            layoutDictEntries.append(("Layout1", sheetLayoutHandles[0]))
        }
        writer.writeDictionary(
            handle: layoutDictH, owner: rootDictH, entries: layoutDictEntries)
        writer.writeDictionary(
            handle: plotSettingsDictH, owner: rootDictH,
            entries: zip(namedSetups, namedSetupHandles).map {
                (name: $0.name, handle: $1)
            })
        for (setup, handle) in zip(namedSetups, namedSetupHandles) {
            var data = Self.layoutData(fromPlotSettings: setup.settings)
            data.pageSetupName = setup.name
            writer.writePlotSettingsObject(
                handle: handle, owner: plotSettingsDictH,
                data: data, isModel: setup.isModelType)
        }
        writer.writeDictionaryWithDefault(
            handle: plotStyleNameDictH, owner: rootDictH,
            entries: [("Normal", placeholderH)], defaultHandle: placeholderH)
        let modelView = views.first(where: { $0.kind == .model })
        writer.writeLayout(
            handle: modelLayoutH, owner: layoutDictH, name: "Model",
            tabOrder: 0, isModel: true, blockRecordHandle: modelPlan.headerHandle,
            extentsMin: extMin, extentsMax: extMax,
            settings: modelView.map { Self.layoutData(for: $0.document) })
        for (index, plan) in paperPlans.enumerated() {
            let sheetView = index < sheetViews.count ? sheetViews[index] : nil
            writer.writeLayout(
                handle: sheetLayoutHandles[index], owner: layoutDictH,
                name: sheetView?.name ?? "Layout1",
                tabOrder: Int16(index + 1), isModel: false,
                blockRecordHandle: plan.headerHandle,
                extentsMin: extMin, extentsMax: extMax,
                settings: sheetView.map { Self.layoutData(for: $0.document) },
                viewportHandles: viewportHandlesBySheet[index],
                lastViewportHandle: viewportHandlesBySheet[index].first ?? 0)
        }
        if tableStyleDictH != 0 {
            writer.writeDictionary(
                handle: tableStyleDictH, owner: rootDictH,
                entries: tableStyleDictEntries.map { ($0.name, $0.handle) })
        }
        var rootEntries = [
            ("ACAD_GROUP", groupDictH),
            ("ACAD_LAYOUT", layoutDictH),
            ("ACAD_MLINESTYLE", mlineDictH),
            ("ACAD_PLOTSETTINGS", plotSettingsDictH),
            ("ACAD_PLOTSTYLENAME", plotStyleNameDictH),
        ]
        if tableStyleDictH != 0 {
            rootEntries.append(("ACAD_TABLESTYLE", tableStyleDictH))
        }
        writer.writeDictionary(handle: rootDictH, owner: 0, entries: rootEntries)

        // MARK: Sections + file assembly
        let objectsData = writer.output
        var vars = DWGHeaderWriteVars()
        vars.handseed = handseed
        vars.currentLayerHandle = layerHandles["0"] ?? 0
        vars.currentTextStyleHandle = styleHandles["Standard"] ?? 0
        vars.currentLinetypeHandle = linetypeHandles["BYLAYER"] ?? 0
        vars.currentVXHandle = vpentControlH
        vars.currentDimStyleHandle = dimStyleEntryH
        vars.dimTextStyleHandle = styleHandles["Standard"] ?? 0
        vars.groupDictHandle = groupDictH
        vars.mlineStyleDictHandle = mlineDictH
        vars.namedObjectsHandle = rootDictH
        vars.blockControlHandle = blockControlH
        vars.layerControlHandle = layerControlH
        vars.styleControlHandle = styleControlH
        vars.linetypeControlHandle = ltypeControlH
        vars.viewControlHandle = viewControlH
        vars.ucsControlHandle = ucsControlH
        vars.vportControlHandle = vportControlH
        vars.appidControlHandle = appidControlH
        vars.dimstyleControlHandle = dimstyleControlH
        vars.vpentHdrControlHandle = vpentControlH
        vars.paperSpaceBlockHandle = paperPlans[0].headerHandle
        vars.psltscale = firstDoc.paperSpaceLinetypeScale != 0
        vars.linetypeScale = firstDoc.globalLineTypeScale
        vars.pstyleMode = firstDoc.pstyleMode != 0
        vars.insertionUnits = Int16(firstDoc.unit.dxfINSUNITS)
        vars.tilemodeModel = tileMode != 0
        vars.modelSpaceBlockHandle = modelPlan.headerHandle
        vars.byLayerLinetypeHandle = linetypeHandles["BYLAYER"] ?? 0
        vars.byBlockLinetypeHandle = linetypeHandles["BYBLOCK"] ?? 0
        vars.continuousLinetypeHandle = linetypeHandles["CONTINUOUS"] ?? 0
        vars.extentsMin = extMin
        vars.extentsMax = extMax

        let headerData = DWGHeaderWriter.writeHeader(
            vars, tier: target.tier, dxfVersionRaw: target.dxfVersionRaw)
        let classesData = DWGClassesWriter.writeClasses(
            DWGClassesWriter.defaultClassesAC1015,
            tier: target.tier, dxfVersionRaw: target.dxfVersionRaw)
        let template = DWGMiscSections.template()
        let auxData = DWGMiscSections.auxHeader(
            handseed: handseed, internalVersion: target.auxInternalVersion,
            r2018Plus: target == .ac1032)
        let preview = DWGMiscSections.emptyPreview()

        if target == .ac1021 {
            let handlesData = DWGHandlesWriter.writeHandles(
                writer.handleMap.map { (handle: $0.handle, offset: Int64($0.offset)) },
                sectionOffset: 0)
            // Physical stream order mirrors acadrust write_ac21_impl.
            return DWGFileWriterAC21.assemble(
                versionRaw: target.dxfVersionRaw,
                sections: [
                    (name: "AcDb:SummaryInfo", data: DWGMiscSections.summaryInfoUTF16()),
                    (name: "AcDb:Preview", data: preview),
                    (name: "AcDb:AppInfo", data: DWGMiscSections.appInfo()),
                    (name: "AcDb:FileDepList", data: DWGMiscSections.fileDepList()),
                    (name: "AcDb:RevHistory", data: DWGMiscSections.revHistory()),
                    (name: "AcDb:AcDbObjects", data: objectsData),
                    (name: "AcDb:ObjFreeSpace", data: DWGMiscSections.objFreeSpace(
                        handleCount: writer.handleMap.count, is64Bit: true)),
                    (name: "AcDb:Template", data: template),
                    (name: "AcDb:Handles", data: handlesData),
                    (name: "AcDb:Classes", data: classesData),
                    (name: "AcDb:AuxHeader", data: auxData),
                    (name: "AcDb:Header", data: headerData),
                ])
        }
        switch target {
        case .ac1015:
            let freeSpace = DWGMiscSections.objFreeSpace(handleCount: writer.handleMap.count)
            let objectsOffset = 0x61 + headerData.count + classesData.count
                + freeSpace.count + template.count + auxData.count
            let handlesData = DWGHandlesWriter.writeHandles(
                writer.handleMap.map { (handle: $0.handle, offset: Int64($0.offset)) },
                sectionOffset: Int64(objectsOffset))
            return assembleAC15(
                header: headerData, classes: classesData, objFreeSpace: freeSpace,
                template: template, auxHeader: auxData, objects: objectsData,
                handles: handlesData, preview: preview)
        case .ac1018, .ac1021, .ac1024, .ac1027, .ac1032:
            let freeSpace = DWGMiscSections.objFreeSpace(
                handleCount: writer.handleMap.count, is64Bit: true)
            let handlesData = DWGHandlesWriter.writeHandles(
                writer.handleMap.map { (handle: $0.handle, offset: Int64($0.offset)) },
                sectionOffset: 0)
            return assembleAC18(
                versionRaw: target.dxfVersionRaw,
                sections: [
                    (name: "AcDb:Header", data: headerData, compressed: true, pageSize: 0x7400),
                    (name: "AcDb:Classes", data: classesData, compressed: true, pageSize: 0x7400),
                    (name: "AcDb:SummaryInfo", data: DWGMiscSections.summaryInfo(), compressed: false, pageSize: 0x100),
                    (name: "AcDb:Preview", data: preview, compressed: false, pageSize: max(0x20, (preview.count + 0x1F) & ~0x1F)),
                    (name: "AcDb:AppInfo", data: DWGMiscSections.appInfo(), compressed: false, pageSize: 0x200),
                    (name: "AcDb:RevHistory", data: DWGMiscSections.revHistory(), compressed: true, pageSize: 0x7400),
                    (name: "AcDb:AuxHeader", data: auxData, compressed: true, pageSize: 0x7400),
                    (name: "AcDb:AcDbObjects", data: objectsData, compressed: true, pageSize: 0x7400),
                    (name: "AcDb:ObjFreeSpace", data: freeSpace, compressed: true, pageSize: 0x7400),
                    (name: "AcDb:Template", data: template, compressed: true, pageSize: 0x7400),
                    (name: "AcDb:Handles", data: handlesData, compressed: true, pageSize: 0x7400),
                ])
        }
    }

    private static func assembleAC15(
        header: [UInt8], classes: [UInt8], objFreeSpace: [UInt8],
        template: [UInt8], auxHeader: [UInt8], objects: [UInt8],
        handles: [UInt8], preview: [UInt8]
    ) -> [UInt8] {
        let fileHeaderSize = 0x61
        let ordered: [(number: UInt8?, size: Int)] = [
            (0, header.count), (1, classes.count), (3, objFreeSpace.count),
            (4, template.count), (5, auxHeader.count), (nil, objects.count),
            (2, handles.count), (nil, preview.count),
        ]
        var seekers: [Int] = []
        var cursor = fileHeaderSize
        for entry in ordered {
            seekers.append(cursor)
            cursor += entry.size
        }
        var out: [UInt8] = []
        out.append(contentsOf: Array("AC1015".utf8))
        out.append(contentsOf: [0, 0, 0, 0, 0, 15, 1])
        let previewSeeker = seekers.last ?? 0
        out.append(contentsOf: withUnsafeBytes(of: Int32(previewSeeker).littleEndian) { Array($0) })
        out.append(contentsOf: [0x1B, 0x19])
        out.append(contentsOf: withUnsafeBytes(of: UInt16(30).littleEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: Int32(6).littleEndian) { Array($0) })
        let locators = zip(ordered, seekers)
            .compactMap { entry, seeker in entry.number.map { (number: $0, seeker: seeker, size: entry.size) } }
            .sorted { $0.number < $1.number }
        for locator in locators {
            out.append(locator.number)
            out.append(contentsOf: withUnsafeBytes(of: Int32(locator.seeker).littleEndian) { Array($0) })
            out.append(contentsOf: withUnsafeBytes(of: Int32(locator.size).littleEndian) { Array($0) })
        }
        let crc = DWGChecksum.crc16(seed: DWGChecksum.crc16Seed, data: out)
        out.append(UInt8(crc & 0xFF))
        out.append(UInt8(crc >> 8))
        out.append(contentsOf: [
            0x95, 0xA0, 0x4E, 0x28, 0x99, 0x82, 0x1A, 0xE5,
            0x5E, 0x41, 0xE0, 0x5F, 0x9D, 0x3A, 0x4D, 0x00,
        ])
        for section in [header, classes, objFreeSpace, template, auxHeader, objects, handles, preview] {
            out.append(contentsOf: section)
        }
        return out
    }

    // MARK: - AC18 paged assembly (mirrors file_header_ac18.rs)

    private struct AC18LocalMap {
        var pageNumber: Int32 = 0
        var seeker: Int64 = 0
        var size: Int64 = 0
        var offset: UInt64 = 0
        var compressedSize: UInt64 = 0
        var decompressedSize: UInt64 = 0
        var pageSizeField: Int64 = 0
        var checksum: UInt32 = 0
        var oda: UInt32 = 0
        var sectionMapType: Int32 = 0
        var compression: Int32 = 2
    }

    private static func assembleAC18(
        versionRaw: String,
        sections: [(name: String, data: [UInt8], compressed: Bool, pageSize: Int)]
    ) -> [UInt8] {
        let pageTypeData: Int32 = 0x4163043B
        let pageTypeSectionMap: Int32 = 0x4163003B
        let pageTypePageMap: Int32 = 0x41630E3B
        let magic = DWGChecksum.magicSequence()
        var out = [UInt8](repeating: 0, count: 0x100)
        var localMaps: [AC18LocalMap] = []
        struct Descriptor {
            var name: String
            var sectionId: Int32
            var totalSize: UInt64
            var maxPageSize: Int32
            var compressedCode: Int32
            var pages: [AC18LocalMap] = []
        }
        var descriptors: [Descriptor] = []
        let compressor = DWGCompressAC18()

        func writeMagicAlign() {
            let padding = out.count % 0x20
            if padding > 0 { out.append(contentsOf: magic[..<padding]) }
        }
        func le32(_ v: Int32) -> [UInt8] {
            withUnsafeBytes(of: v.littleEndian) { Array($0) }
        }
        func leU32(_ v: UInt32) -> [UInt8] {
            withUnsafeBytes(of: v.littleEndian) { Array($0) }
        }
        func le64(_ v: UInt64) -> [UInt8] {
            withUnsafeBytes(of: v.littleEndian) { Array($0) }
        }
        func leI64(_ v: Int64) -> [UInt8] {
            withUnsafeBytes(of: v.littleEndian) { Array($0) }
        }
        func dataPageHeader(
            sectionId: Int32, map: AC18LocalMap, checksum: UInt32
        ) -> [UInt8] {
            var header: [UInt8] = []
            header.append(contentsOf: le32(pageTypeData))
            header.append(contentsOf: le32(sectionId))
            header.append(contentsOf: le32(Int32(map.compressedSize)))
            header.append(contentsOf: le32(Int32(map.pageSizeField)))
            header.append(contentsOf: leI64(Int64(bitPattern: map.offset)))
            header.append(contentsOf: leU32(checksum))
            header.append(contentsOf: leU32(map.oda))
            return header
        }

        var nextSectionId: Int32 = 1
        for section in sections {
            var descriptor = Descriptor(
                name: section.name, sectionId: nextSectionId,
                totalSize: UInt64(section.data.count),
                maxPageSize: Int32(section.pageSize),
                compressedCode: section.compressed ? 2 : 1)
            nextSectionId += 1
            let decompSize = section.pageSize
            var chunks: [(offset: Int, bytes: ArraySlice<UInt8>)] = []
            var index = 0
            while index * decompSize < section.data.count {
                let offset = index * decompSize
                let end = min(offset + decompSize, section.data.count)
                let isLast = end == section.data.count
                let slice = section.data[offset..<end]
                if !(isLast && slice.count < decompSize && slice.allSatisfy { $0 == 0 }) {
                    chunks.append((offset, slice))
                }
                index += 1
            }
            for chunk in chunks {
                var padded = [UInt8](repeating: 0, count: decompSize)
                padded.replaceSubrange(0..<chunk.bytes.count, with: chunk.bytes)
                let encoded = section.compressed
                    ? compressor.compress(source: padded, totalSize: decompSize)
                    : padded
                writeMagicAlign()
                var map = AC18LocalMap()
                map.seeker = Int64(out.count)
                map.offset = UInt64(chunk.offset)
                map.pageNumber = Int32(localMaps.count) + 1
                map.oda = DWGChecksum.adler32(seed: 0, data: encoded)
                let diff = DWGChecksum.compressionPadding(length: encoded.count)
                map.compressedSize = UInt64(encoded.count)
                map.decompressedSize = UInt64(chunk.bytes.count)
                map.pageSizeField = Int64(encoded.count) + 32 + Int64(diff)
                let header0 = dataPageHeader(
                    sectionId: descriptor.sectionId, map: map, checksum: 0)
                map.checksum = DWGChecksum.adler32(seed: map.oda, data: header0)
                var header = dataPageHeader(
                    sectionId: descriptor.sectionId, map: map, checksum: map.checksum)
                DWGChecksum.applyMask(&header, streamPosition: UInt64(map.seeker))
                out.append(contentsOf: header)
                out.append(contentsOf: encoded)
                if section.compressed {
                    out.append(contentsOf: magic[..<diff])
                }
                map.size = Int64(out.count) - map.seeker
                descriptor.pages.append(map)
                localMaps.append(map)
            }
            descriptors.append(descriptor)
        }

        let dataPageCount = localMaps.count
        let sectionArrayPageSize = UInt32(dataPageCount + 2)
        let sectionPageMapId = sectionArrayPageSize
        let sectionMapId = sectionArrayPageSize - 1

        // Section map page
        func systemPage(type: Int32, stream: [UInt8]) -> AC18LocalMap {
            writeMagicAlign()
            var holder = AC18LocalMap()
            holder.sectionMapType = type
            holder.compression = 2
            holder.seeker = Int64(out.count)
            holder.decompressedSize = UInt64(stream.count)
            let compressed = compressor.compress(source: stream, totalSize: stream.count)
            holder.compressedSize = UInt64(compressed.count)
            func headerBytes(_ checksum: UInt32) -> [UInt8] {
                var h: [UInt8] = []
                h.append(contentsOf: le32(type))
                h.append(contentsOf: le32(Int32(stream.count)))
                h.append(contentsOf: le32(Int32(compressed.count)))
                h.append(contentsOf: le32(2))
                h.append(contentsOf: leU32(checksum))
                return h
            }
            var checksum = DWGChecksum.adler32(seed: 0, data: headerBytes(0))
            checksum = DWGChecksum.adler32(seed: checksum, data: compressed)
            holder.checksum = checksum
            out.append(contentsOf: headerBytes(checksum))
            out.append(contentsOf: compressed)
            holder.size = Int64(out.count) - holder.seeker
            return holder
        }

        var descriptorStream: [UInt8] = []
        let descCount = Int32(descriptors.count + 1)
        descriptorStream.append(contentsOf: le32(descCount))
        descriptorStream.append(contentsOf: le32(2))
        descriptorStream.append(contentsOf: le32(0x7400))
        descriptorStream.append(contentsOf: le32(0))
        descriptorStream.append(contentsOf: le32(descCount))
        descriptorStream.append(contentsOf: le64(0))
        descriptorStream.append(contentsOf: le32(0))
        descriptorStream.append(contentsOf: le32(0x7400))
        descriptorStream.append(contentsOf: le32(1))
        descriptorStream.append(contentsOf: le32(2))
        descriptorStream.append(contentsOf: le32(0))
        descriptorStream.append(contentsOf: le32(0))
        descriptorStream.append(contentsOf: [UInt8](repeating: 0, count: 64))
        for descriptor in descriptors {
            descriptorStream.append(contentsOf: le64(descriptor.totalSize))
            descriptorStream.append(contentsOf: le32(Int32(descriptor.pages.count)))
            descriptorStream.append(contentsOf: le32(descriptor.maxPageSize))
            descriptorStream.append(contentsOf: le32(1))
            descriptorStream.append(contentsOf: le32(descriptor.compressedCode))
            descriptorStream.append(contentsOf: le32(descriptor.sectionId))
            descriptorStream.append(contentsOf: le32(0))
            var nameBuf = [UInt8](repeating: 0, count: 64)
            let nameBytes = Array(descriptor.name.utf8)
            nameBuf.replaceSubrange(0..<min(64, nameBytes.count), with: nameBytes.prefix(64))
            descriptorStream.append(contentsOf: nameBuf)
            for page in descriptor.pages {
                descriptorStream.append(contentsOf: le32(page.pageNumber))
                descriptorStream.append(contentsOf: le32(Int32(page.compressedSize)))
                descriptorStream.append(contentsOf: le64(page.offset))
            }
        }
        var sectionMapHolder = systemPage(type: pageTypeSectionMap, stream: descriptorStream)
        let padCount = DWGChecksum.compressionPadding(
            length: Int(Int64(out.count) - sectionMapHolder.seeker))
        out.append(contentsOf: magic[..<padCount])
        sectionMapHolder.size = Int64(out.count) - sectionMapHolder.seeker
        sectionMapHolder.pageNumber = Int32(localMaps.count) + 1
        localMaps.append(sectionMapHolder)

        // Page map page
        writeMagicAlign()
        var pageMapHolder = AC18LocalMap()
        pageMapHolder.sectionMapType = pageTypePageMap
        pageMapHolder.compression = 2
        pageMapHolder.pageNumber = Int32(localMaps.count) + 1
        localMaps.append(pageMapHolder)
        let selfIndex = localMaps.count - 1
        let counter = localMaps.count * 8
        let pageMapSeeker = Int64(out.count)
        let pageMapSize = Int64(counter + DWGChecksum.compressionPadding(length: counter))
        localMaps[selfIndex].seeker = pageMapSeeker
        localMaps[selfIndex].size = pageMapSize
        var pageMapStream: [UInt8] = []
        for item in localMaps {
            pageMapStream.append(contentsOf: le32(item.pageNumber))
            pageMapStream.append(contentsOf: le32(Int32(item.size)))
        }
        let lastIndex = localMaps.count - 1
        localMaps[lastIndex].decompressedSize = UInt64(pageMapStream.count)
        let pmCompressed = compressor.compress(source: pageMapStream, totalSize: pageMapStream.count)
        localMaps[lastIndex].compressedSize = UInt64(pmCompressed.count)
        func pmHeader(_ checksum: UInt32) -> [UInt8] {
            var h: [UInt8] = []
            h.append(contentsOf: le32(pageTypePageMap))
            h.append(contentsOf: le32(Int32(pageMapStream.count)))
            h.append(contentsOf: le32(Int32(pmCompressed.count)))
            h.append(contentsOf: le32(2))
            h.append(contentsOf: leU32(checksum))
            return h
        }
        var pmChecksum = DWGChecksum.adler32(seed: 0, data: pmHeader(0))
        pmChecksum = DWGChecksum.adler32(seed: pmChecksum, data: pmCompressed)
        localMaps[lastIndex].checksum = pmChecksum
        out.append(contentsOf: pmHeader(pmChecksum))
        out.append(contentsOf: pmCompressed)

        let lastPage = localMaps.last!
        let lastPageId = lastPage.pageNumber
        let lastSectionAddr = UInt64(bitPattern: lastPage.seeker)
            &+ UInt64(bitPattern: pageMapSize) &- 256
        let sectionAmount = UInt32(localMaps.count)
        let pageMapAddress = UInt64(bitPattern: pageMapSeeker)

        // Inner header (second copy appended, first copy written at 0x80 below)
        let secondHeaderAddr = UInt64(out.count)
        var inner = [UInt8](repeating: 0, count: 0x6C)
        func put32(_ offset: Int, _ v: UInt32) {
            inner.replaceSubrange(offset..<(offset + 4), with: leU32(v))
        }
        func putI32(_ offset: Int, _ v: Int32) {
            inner.replaceSubrange(offset..<(offset + 4), with: le32(v))
        }
        func put64(_ offset: Int, _ v: UInt64) {
            inner.replaceSubrange(offset..<(offset + 8), with: le64(v))
        }
        inner.replaceSubrange(0..<12, with: Array("AcFssFcAJMB\0".utf8))
        putI32(0x10, 0x6C)
        putI32(0x14, 0x04)
        putI32(0x24, 1)
        putI32(0x28, lastPageId)
        put64(0x2C, lastSectionAddr)
        put64(0x34, secondHeaderAddr)
        put32(0x3C, 0)
        put32(0x40, sectionAmount)
        putI32(0x44, 0x20)
        putI32(0x48, 0x80)
        putI32(0x4C, 0x40)
        put32(0x50, sectionPageMapId)
        put64(0x54, pageMapAddress &- 256)
        put32(0x5C, sectionMapId)
        put32(0x60, sectionArrayPageSize)
        let innerCrc = DWGChecksum.crc32(data: inner)
        put32(0x68, innerCrc)
        DWGChecksum.applyMagicSequence(&inner)
        out.append(contentsOf: inner)

        // Metadata at 0x00
        var meta: [UInt8] = []
        meta.append(contentsOf: Array(versionRaw.utf8))
        meta.append(contentsOf: [0, 0, 0, 0, 0])
        meta.append(0) // maintenance
        meta.append(3)
        let previewAddr = descriptors.first(where: { $0.name == "AcDb:Preview" })?
            .pages.first.map { UInt32($0.seeker) + 0x20 } ?? 0
        meta.append(contentsOf: leU32(previewAddr))
        meta.append(33)
        meta.append(0) // app maintenance
        meta.append(contentsOf: withUnsafeBytes(of: UInt16(30).littleEndian) { Array($0) })
        meta.append(contentsOf: [0, 0, 0])
        meta.append(contentsOf: le32(0)) // security
        meta.append(contentsOf: le32(0)) // unknown
        let summaryAddr = descriptors.first(where: { $0.name == "AcDb:SummaryInfo" })?
            .pages.first.map { UInt32($0.seeker) + 0x20 } ?? 0
        meta.append(contentsOf: leU32(summaryAddr))
        meta.append(contentsOf: leU32(0)) // VBA
        meta.append(contentsOf: le32(0x80))
        let appInfoAddr = descriptors.first(where: { $0.name == "AcDb:AppInfo" })?
            .pages.first.map { UInt32($0.seeker) + 0x20 } ?? 0
        meta.append(contentsOf: leU32(appInfoAddr))
        meta.append(contentsOf: [UInt8](repeating: 0, count: 80))
        meta.append(contentsOf: inner)
        meta.append(contentsOf: magic[236..<256])
        out.replaceSubrange(0..<meta.count, with: meta)
        return out
    }

    /// Paper size in DWG layout units (plot-paper units of the
    /// sheet's plot settings; inches when units == 0).
    static func paperSizeDWGUnits(for document: CADDocument) -> (width: Double, height: Double) {
        if let settings = document.plotSettings {
            return (toDWGUnits(settings.paperWidthMM, units: settings.plotPaperUnits),
                    toDWGUnits(settings.paperHeightMM, units: settings.plotPaperUnits))
        }
        if let layout = document.layoutSettings {
            return (toDWGUnits(layout.paperWidthMM, units: layout.plotPaperUnits),
                    toDWGUnits(layout.paperHeightMM, units: layout.plotPaperUnits))
        }
        return (420, 297)
    }

    private static func toDWGUnits(_ mm: Double, units: Int) -> Double {
        units == 0 ? mm / 25.4 : mm
    }

    /// CADPlotSettings as raw DWG plot-settings data (inverse of
    /// DWGDocumentBuilder.layoutEntry + CADPlotSettings(layout:)).
    static func layoutData(fromPlotSettings s: CADPlotSettings) -> DWGLayoutData {
        var data = DWGLayoutData()
        do {
            let units = s.plotPaperUnits
            data.pageSetupName = s.pageSetupName
            data.plotConfigName = s.plotConfigName
            data.canonicalMediaName = s.canonicalMediaName
            data.plotViewName = s.plotViewName
            data.styleSheet = s.styleSheet
            data.marginL = toDWGUnits(s.marginLM, units: units)
            data.marginB = toDWGUnits(s.marginBM, units: units)
            data.marginR = toDWGUnits(s.marginRM, units: units)
            data.marginT = toDWGUnits(s.marginTM, units: units)
            data.paperWidth = toDWGUnits(s.paperWidthMM, units: units)
            data.paperHeight = toDWGUnits(s.paperHeightMM, units: units)
            data.plotOriginX = toDWGUnits(s.plotOriginXMM, units: units)
            data.plotOriginY = toDWGUnits(s.plotOriginYMM, units: units)
            data.plotPaperUnits = Int16(clamping: units)
            data.plotRotation = Int16(clamping: s.plotRotation)
            data.plotType = Int16(clamping: s.plotType)
            data.windowMinX = s.plotWindowMinX
            data.windowMinY = s.plotWindowMinY
            data.windowMaxX = s.plotWindowMaxX
            data.windowMaxY = s.plotWindowMaxY
            data.customScaleNumerator = s.customScaleNumerator
            data.customScaleDenominator = s.customScaleDenominator
            data.standardScaleType = Int16(clamping: s.standardScaleType)
            data.standardScaleFactor = s.standardScaleFactor
            data.paperImageOriginX = s.paperImageOriginX
            data.paperImageOriginY = s.paperImageOriginY
            data.shadePlotMode = Int16(clamping: s.shadePlotMode)
            data.shadePlotResolution = Int16(clamping: s.shadePlotResolution)
            data.shadePlotCustomDPI = Int16(clamping: s.shadePlotCustomDPI)
            data.plotFlags = Int16(clamping: s.plotFlags)
            data.layoutFlags = Int16(clamping: s.layoutFlags)
        }
        data.minimumLimits = Vector3(x: 0, y: 0, z: 0)
        data.maximumLimits = Vector3(x: 12, y: 9, z: 0)
        return data
    }

    /// View document's plot/layout settings as raw DWG layout data.
    static func layoutData(for document: CADDocument) -> DWGLayoutData {
        if let s = document.plotSettings {
            return layoutData(fromPlotSettings: s)
        }
        var data = DWGLayoutData()
        if let layout = document.layoutSettings {
            let units = layout.plotPaperUnits
            data.marginL = toDWGUnits(layout.marginLM, units: units)
            data.marginB = toDWGUnits(layout.marginBM, units: units)
            data.marginR = toDWGUnits(layout.marginRM, units: units)
            data.marginT = toDWGUnits(layout.marginTM, units: units)
            data.paperWidth = toDWGUnits(layout.paperWidthMM, units: units)
            data.paperHeight = toDWGUnits(layout.paperHeightMM, units: units)
            data.canonicalMediaName = layout.paperName ?? ""
            data.plotPaperUnits = Int16(clamping: units)
            data.plotRotation = Int16(clamping: layout.plotRotation)
        } else {
            data.paperWidth = 297
            data.paperHeight = 210
        }
        data.minimumLimits = Vector3(x: 0, y: 0, z: 0)
        data.maximumLimits = Vector3(x: 12, y: 9, z: 0)
        return data
    }

    private static func lineWeightIndex(_ mm: Double) -> UInt8 {
        let table: [Double] = [
            0, 0.05, 0.09, 0.13, 0.15, 0.18, 0.20, 0.25, 0.30, 0.35,
            0.40, 0.50, 0.53, 0.60, 0.70, 0.80, 0.90, 1.00, 1.06, 1.20,
            1.40, 1.58, 2.00, 2.11,
        ]
        var best = 0
        var bestDiff = Double.greatestFiniteMagnitude
        for (i, v) in table.enumerated() {
            let diff = abs(v - mm)
            if diff < bestDiff { bestDiff = diff; best = i }
        }
        return UInt8(best)
    }

    private static func layerColorValue(_ layer: Layer) -> DWGColorValue {
        if case .aci(let index) = layer.colorSource {
            return .index(Int16(clamping: index))
        }
        return .rgb(r: layer.color.r, g: layer.color.g, b: layer.color.b)
    }
}
