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
        views: [DrawingView], target: DWGWriteTarget = .ac1015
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
        let layout1H = alloc()

        struct BlockPlan {
            var name: String
            var headerHandle: UInt64
            var beginHandle: UInt64
            var endHandle: UInt64
            var entityHandles: [UInt64] = []
            var source: CADBlock?
            var isModel = false
            var isPaper = false
        }
        var blockPlans: [BlockPlan] = []
        var modelPlan = BlockPlan(
            name: "*Model_Space", headerHandle: alloc(),
            beginHandle: alloc(), endHandle: 0, isModel: true)
        var paperPlan = BlockPlan(
            name: "*Paper_Space", headerHandle: alloc(),
            beginHandle: alloc(), endHandle: 0, isPaper: true)

        // Convert view/block geometry into write-ready entities first so
        // unsupported content fails before any bytes are produced.
        func primCommon(layerID: UUID) -> DWGEntityWriteCommon {
            var common = DWGEntityWriteCommon(handle: 0)
            let layerName = views.lazy.compactMap { $0.document.allLayers.first { $0.handle == layerID } }.first?.name
            common.layerHandle = layerName.flatMap { layerHandles[$0] } ?? layerHandles["0"] ?? 0
            return common
        }
        func dwgPoint(_ p: Vector3) -> Vector3 { Vector3(x: p.x, y: -p.y, z: p.z) }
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
            _ prim: CADPrimitive, common: DWGEntityWriteCommon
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
                if let width = mtextWidth {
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
                    let data = DWGMTextData(
                        insertionPoint: dwgPoint(pos),
                        xDirection: Vector3(x: cos(-rotation), y: sin(-rotation), z: 0),
                        rectangleWidth: width, height: height,
                        attachmentPoint: attachment, value: text,
                        styleHandle: styleHandle)
                    return { w, common in
                        var c = common; c.color = col
                        w.writeMText(common: c, mtext: data)
                    }
                }
                let data = DWGTextData(
                    insertionPoint: dwgPoint(pos), alignmentPoint: dwgPoint(pos),
                    height: height, rotation: -rotation, value: text,
                    horizontalAlignment: Int16(alignH),
                    verticalAlignment: Int16(alignV),
                    styleHandle: styleHandle)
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
                let hatch = DWGHatchData(
                    patternName: pattern, isSolid: pattern == "SOLID",
                    patternAngle: -angle, patternScale: scale,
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
                let hatch = DWGHatchData(
                    patternName: pattern, isSolid: pattern == "SOLID",
                    patternAngle: -angle, patternScale: scale, loops: [loop])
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
                    default:
                        throw NativeDWGError.notImplemented(
                            "Native DWG write of transformed primitive \(prim)")
                    }
                }
                out.append((common, writePrim(baked, common: common)))
            }
            return out
        }

        // Model / paper entities in view order.
        var modelWrites: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)] = []
        var paperWrites: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)] = []
        var insertWrites: [(common: DWGEntityWriteCommon, blockKey: String, data: (point: Vector3, sx: Double, sy: Double, sz: Double, rot: Double), isPaper: Bool)] = []
        var dimensionsToWrite: [(common: DWGEntityWriteCommon, metadata: CADDimensionMetadata, blockID: UUID?, isPaper: Bool)] = []
        var leadersToWrite: [(common: DWGEntityWriteCommon, data: CADLeaderData, isPaper: Bool)] = []
        for view in views {
            let isPaper = view.kind == .sheet
            for entity in view.document.entitiesView {
                if entity.arrayData != nil {
                    throw NativeDWGError.notImplemented(
                        "Native DWG write of array entities")
                }
                if let leaderBox = entity.leaderData {
                    var common = primCommon(layerID: entity.layerID)
                    common.handle = 0
                    common.entityMode = 2 // block-owned shorthand; mode 0 entities are dropped by ODA audit
                    common.lineWeightIndex = 29 // ByLayer (ODA drops lw=0 leaders)
                    leadersToWrite.append((
                        common: common, data: leaderBox.value, isPaper: isPaper))
                    continue
                }
                if let dimBox = entity.dimensionMetadata {
                    var common = primCommon(layerID: entity.layerID)
                    common.handle = 0
                    common.entityMode = 2 // block-owned shorthand; mode 0 entities are dropped by ODA audit
                    common.lineWeightIndex = 29 // ByLayer
                    dimensionsToWrite.append((
                        common: common, metadata: dimBox.value,
                        blockID: entity.blockID, isPaper: isPaper))
                    continue
                }
                if let blockID = entity.blockID,
                   let block = view.document.block(for: blockID) {
                    guard entity.attributeValues.isEmpty else {
                        throw NativeDWGError.notImplemented(
                            "Native DWG write of INSERT attribute values")
                    }
                    let m = entity.transform.rawElements
                    guard abs(m[2]) < 1e-9, abs(m[6]) < 1e-9,
                          abs(m[8]) < 1e-9, abs(m[9]) < 1e-9, m[10] > 0 else {
                        throw NativeDWGError.notImplemented(
                            "Native DWG write of INSERT with non-planar transform")
                    }
                    var common = primCommon(layerID: entity.layerID)
                    common.handle = 0
                    common.entityMode = 2 // block-owned shorthand; mode 0 entities are dropped by ODA audit
                    let insertPoint = Vector3(
                        x: entity.transform.position.x,
                        y: -entity.transform.position.y,
                        z: entity.transform.position.z)
                    let rotation = -atan2(m[4], m[0])
                    insertWrites.append((
                        common, block.name.uppercased(),
                        (insertPoint, entity.transform.scale.x,
                         entity.transform.scale.y, entity.transform.scale.z, rotation),
                        isPaper))
                } else {
                    let baked = try bakeEntity(entity)
                    if isPaper { paperWrites.append(contentsOf: baked) }
                    else { modelWrites.append(contentsOf: baked) }
                }
            }
        }

        // User block geometry (prims already in block-local coordinates).
        var userBlockWrites: [String: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)]] = [:]
        for key in blockOrder {
            guard let block = blocksByName[key] else { continue }
            var writes: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)] = []
            for prim in block.geometry {
                guard isSupported(prim) else {
                    throw NativeDWGError.notImplemented(
                        "Native DWG write of block primitive \(prim)")
                }
                var common = DWGEntityWriteCommon(handle: 0)
                common.layerHandle = layerHandles["0"] ?? 0
                writes.append((common, writePrim(prim, common: common)))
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
        paperPlan.entityHandles = planEntities(&paperWrites, owner: paperPlan.headerHandle, mode: 0)
        paperPlan.endHandle = alloc()
        blockPlans = [modelPlan, paperPlan]
        var insertHandlesByBlock: [String: [UInt64]] = [:]
        for key in blockOrder {
            var plan = BlockPlan(
                name: blocksByName[key]?.name ?? key,
                headerHandle: alloc(), beginHandle: alloc(), endHandle: 0,
                source: blocksByName[key])
            var writes = userBlockWrites[key] ?? []
            plan.entityHandles = planEntities(&writes, owner: plan.headerHandle, mode: 0)
            userBlockWrites[key] = writes
            plan.endHandle = alloc()
            blockPlans.append(plan)
        }
        // Inserts live in model/paper lists; allocate after blocks so their
        // handles exist for block-header insert lists. They are written as
        // extra entities appended to model/paper streams below.
        var insertPlan: [(common: DWGEntityWriteCommon, blockKey: String, point: Vector3, sx: Double, sy: Double, sz: Double, rot: Double, isPaper: Bool)] = []
        for insert in insertWrites {
            var common = insert.common
            common.handle = alloc()
            common.ownerHandle = insert.isPaper ? paperPlan.headerHandle : modelPlan.headerHandle
            insertHandlesByBlock[insert.blockKey, default: []].append(common.handle)
            insertPlan.append((
                common, insert.blockKey, insert.data.point,
                insert.data.sx, insert.data.sy, insert.data.sz, insert.data.rot,
                insert.isPaper))
        }
        var dimensionPlan: [(common: DWGEntityWriteCommon, typeCode: Int16, data: DWGDimensionData, isPaper: Bool)] = []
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
            common.ownerHandle = dimension.isPaper
                ? paperPlan.headerHandle : modelPlan.headerHandle
            dimensionPlan.append((common, typeCode, data, dimension.isPaper))
        }
        var leaderPlan: [(common: DWGEntityWriteCommon, data: DWGEntityDecoders.DWGLeaderData,
                          annotation: (common: DWGEntityWriteCommon, mtext: DWGMTextData)?,
                          isPaper: Bool)] = []
        for leader in leadersToWrite {
            let cad = leader.data
            guard cad.branches.count == 1, let branch = cad.branches.first,
                  branch.vertices.count >= 2 else {
                throw NativeDWGError.notImplemented(
                    "Native DWG write of multi-branch leaders")
            }
            guard cad.contentType != .block else {
                throw NativeDWGError.notImplemented(
                    "Native DWG write of block-content leaders")
            }
            var annotation: (common: DWGEntityWriteCommon, mtext: DWGMTextData)?
            var annotationHandle: UInt64 = 0
            if !cad.text.isEmpty {
                var aCommon = leader.common
                aCommon.handle = alloc()
                aCommon.ownerHandle = leader.isPaper
                    ? paperPlan.headerHandle : modelPlan.headerHandle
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
            common.ownerHandle = leader.isPaper
                ? paperPlan.headerHandle : modelPlan.headerHandle
            var data = DWGEntityDecoders.DWGLeaderData()
            data.annotationType = cad.text.isEmpty ? 3 : 0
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
            leaderPlan.append((common, data, annotation, leader.isPaper))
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
        let regularBlockHandles = blockPlans.dropFirst(2).map(\.headerHandle)

        writer.writeBlockControl(
            handle: blockControlH, regular: regularBlockHandles,
            modelSpace: modelPlan.headerHandle, paperSpace: paperPlan.headerHandle)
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
        writer.writeTableControl(typeCode: DWGObjectType.appidControl, handle: appidControlH, entries: [acadAppIdH])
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
                    name: style.name, fontFile: style.fontFile, bigFontFile: "",
                    height: 0, widthFactor: 1, obliqueAngle: 0))
        }
        for name in linetypeNames {
            writer.writeLineTypeEntry(
                handle: linetypeHandles[name.uppercased()]!,
                owner: ltypeControlH, name: name)
        }
        writer.writeAppIdEntry(handle: acadAppIdH, owner: appidControlH, name: "ACAD")
        writer.writeDimStyleEntry(
            handle: dimStyleEntryH, owner: dimstyleControlH,
            name: "Standard", textStyleHandle: styleHandles["Standard"] ?? 0)
        writer.writeVPortEntry(handle: vportEntryH, owner: vportControlH)

        let blockUUIDByPlanName: [String: UInt64] = Dictionary(
            uniqueKeysWithValues: blockPlans.map { ($0.name.uppercased(), $0.headerHandle) })
        for plan in blockPlans {
            writer.writeBlockHeader(
                handle: plan.headerHandle, owner: blockControlH, name: plan.name,
                blockEntityHandle: plan.beginHandle, blockEndHandle: plan.endHandle,
                entityHandles: plan.entityHandles,
                insertHandles: insertHandlesByBlock[plan.name.uppercased()] ?? [])
            var beginCommon = DWGEntityWriteCommon(handle: plan.beginHandle)
            beginCommon.ownerHandle = plan.headerHandle
            beginCommon.entityMode = 0
            beginCommon.layerHandle = layerHandles["0"] ?? 0
            writer.prevHandle = 0
            writer.nextHandle = 0
            writer.writeBlockBegin(common: beginCommon, name: plan.name)
            let writes: [(DWGEntityWriteCommon, (DWGObjectWriter, DWGEntityWriteCommon) -> Void)]
            if plan.isModel { writes = modelWrites }
            else if plan.isPaper { writes = paperWrites }
            else { writes = userBlockWrites[plan.name.uppercased()] ?? [] }
            for (index, entry) in writes.enumerated() {
                writer.prevHandle = index > 0 ? writes[index - 1].0.handle : 0
                writer.nextHandle = index + 1 < writes.count ? writes[index + 1].0.handle : 0
                entry.1(writer, entry.0)
            }
            if plan.isModel || plan.isPaper {
                for dimension in dimensionPlan where dimension.isPaper == plan.isPaper {
                    writer.prevHandle = 0
                    writer.nextHandle = 0
                    writer.writeDimension(
                        common: dimension.common, typeCode: dimension.typeCode,
                        data: dimension.data)
                }
            }
            if plan.isModel || plan.isPaper {
                for leader in leaderPlan where leader.isPaper == plan.isPaper {
                    writer.prevHandle = 0
                    writer.nextHandle = 0
                    if let annotation = leader.annotation {
                        writer.writeMText(common: annotation.common, mtext: annotation.mtext)
                    }
                    writer.writeLeader(common: leader.common, leader: leader.data)
                }
            }
            // Inserts owned by this space.
            if plan.isModel || plan.isPaper {
                for insert in insertPlan where insert.isPaper == plan.isPaper {
                    guard let blockHandle = blockUUIDByPlanName[insert.blockKey] else { continue }
                    writer.prevHandle = 0
                    writer.nextHandle = 0
                    writer.writeInsert(
                        common: insert.common, insertPoint: insert.point,
                        xScale: insert.sx, yScale: insert.sy, zScale: insert.sz,
                        rotation: insert.rot, blockHandle: blockHandle)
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
        writer.writeDictionary(handle: layoutDictH, owner: rootDictH, entries: [
            ("Model", modelLayoutH), ("Layout1", layout1H),
        ])
        writer.writeDictionary(handle: plotSettingsDictH, owner: rootDictH, entries: [])
        writer.writeDictionaryWithDefault(
            handle: plotStyleNameDictH, owner: rootDictH,
            entries: [("Normal", placeholderH)], defaultHandle: placeholderH)
        writer.writeLayout(
            handle: modelLayoutH, owner: layoutDictH, name: "Model",
            tabOrder: 0, isModel: true, blockRecordHandle: modelPlan.headerHandle,
            extentsMin: extMin, extentsMax: extMax)
        writer.writeLayout(
            handle: layout1H, owner: layoutDictH, name: "Layout1",
            tabOrder: 1, isModel: false, blockRecordHandle: paperPlan.headerHandle,
            extentsMin: extMin, extentsMax: extMax)
        writer.writeDictionary(handle: rootDictH, owner: 0, entries: [
            ("ACAD_GROUP", groupDictH),
            ("ACAD_LAYOUT", layoutDictH),
            ("ACAD_MLINESTYLE", mlineDictH),
            ("ACAD_PLOTSETTINGS", plotSettingsDictH),
            ("ACAD_PLOTSTYLENAME", plotStyleNameDictH),
        ])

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
        vars.paperSpaceBlockHandle = paperPlan.headerHandle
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
