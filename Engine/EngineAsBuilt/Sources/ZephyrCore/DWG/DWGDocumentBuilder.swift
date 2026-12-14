import Foundation

// =========================================================================
// MARK: - DWGDocumentBuilder
//
// Walks the AcDb:AcDbObjects handle map in offset order, decodes the
// record types with Swift decoders today (layers, block control/headers,
// text styles, and point/line/circle/arc/ellipse/ray/xline entities),
// and maps them into Zephyr's DXFImportResult using the same internal
// coordinate conventions as DXFEntityConverter (Y negated).
// Undecoded record types are counted in the report, never silently
// dropped without a trace. Mirrors the role of acadrust
// dwg_document_builder.rs at a fraction of its coverage (for now).
// =========================================================================

public struct DWGBuildReport: Sendable {
    public var decodedEntities: Int = 0
    public var decodedLayers: Int = 0
    public var decodedBlocks: Int = 0
    public var skippedByType: [Int16: Int] = [:]
    public var failedRecords: Int = 0
}

private struct DWGDecodedEntity {
    var common: DWGEntityCommon
    var body: Body
    enum Body {
        case prims([CADPrimitive])
        case lwpolyline([CADPrimitive], width: Double?)
        case text(DWGTextData)
        case mtext(DWGMTextData)

        var polylineWidth: Double? {
            if case .lwpolyline(_, let width) = self { return width }
            return nil
        }
    }
}

public enum DWGDocumentBuilder {

    public static func build(
        bytes: [UInt8]
    ) throws -> (result: DXFImportResult, report: DWGBuildReport) {
        let info = try DWGFileHeader.parseHeaderInfo(bytes: bytes)
        let objectsData = try DWGSectionReader.extract(
            bytes: bytes, info: info, name: "AcDb:AcDbObjects").data
        let handlesData = try DWGSectionReader.extract(
            bytes: bytes, info: info, name: "AcDb:Handles").data
        let handleMap = try DWGHandleReader.readHandles(data: handlesData)
        let baseOffset: Int64 = info.sectionLocators.isEmpty ? 0 : info.objectsBaseOffset
        let reader = DWGObjectReader(
            data: objectsData, tier: info.tier,
            dxfVersionRaw: info.versionString,
            handleMap: handleMap, objectsBaseOffset: baseOffset)

        var report = DWGBuildReport()
        var layerDataByHandle: [UInt64: DWGLayerData] = [:]
        var layerOrder: [UInt64] = []
        var blockControl: (entries: [UInt64], modelSpace: UInt64, paperSpace: UInt64)?
        var blockHeaders: [(handle: UInt64, data: DWGBlockHeaderData)] = []
        var textStyles: [String: CADTextStyle] = [:]
        var styleNameByHandle: [UInt64: String] = [:]
        var decoded: [DWGDecodedEntity] = []
        var vertices2DByOwner: [UInt64: [CADPolylineVertex]] = [:]
        var vertices3DByOwner: [UInt64: [Vector3]] = [:]
        var polylines2D: [(common: DWGEntityCommon, flags: Int16, elevation: Double, startWidth: Double, endWidth: Double)] = []
        var polylines3D: [(common: DWGEntityCommon, closedFlag: UInt8)] = []
        var inserts: [(common: DWGEntityCommon, data: DWGInsertData)] = []
        var attribsByOwner: [UInt64: [(tag: String, text: DWGTextData)]] = [:]

        let supportedEntities: Set<Int16> = [
            DWGObjectType.point, DWGObjectType.line, DWGObjectType.circle,
            DWGObjectType.arc, DWGObjectType.ellipse, DWGObjectType.ray,
            DWGObjectType.xline, DWGObjectType.solid, DWGObjectType.face3D,
            DWGObjectType.spline, DWGObjectType.text, DWGObjectType.mtext,
            DWGObjectType.lwpolyline, DWGObjectType.hatch,
        ]
        var dimensions: [(common: DWGEntityCommon, typeCode: Int16, data: DWGDimensionData)] = []
        var leaders: [(common: DWGEntityCommon, data: DWGEntityDecoders.DWGLeaderData)] = []
        var dimStyleNameByHandle: [UInt64: String] = [:]

        for (handle, offset) in reader.handlesByOffset() {
            let record: (typeCode: Int16, reader: DWGMergedReader)
            do {
                record = try reader.readRecordAt(offset: offset)
            } catch {
                report.failedRecords += 1
                continue
            }
            let merged = record.reader
            let type = record.typeCode
            switch type {
            case DWGObjectType.layer:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let data = DWGTableDecoders.readLayer(
                    merged, r2000Plus: reader.r2000Plus,
                    r2007Plus: reader.r2007Plus, r2013Plus: reader.r2013Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                if layerDataByHandle[handle] == nil { layerOrder.append(handle) }
                layerDataByHandle[handle] = data
                report.decodedLayers += 1
            case DWGObjectType.blockControl:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let control = DWGTableDecoders.readBlockControl(merged)
                if merged.hasError { report.failedRecords += 1; continue }
                blockControl = control
            case DWGObjectType.blockHeader:
                let common = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let data = DWGTableDecoders.readBlockHeader(
                    merged, r2000Plus: reader.r2000Plus,
                    r2004Plus: reader.r2004Plus, r2007Plus: reader.r2007Plus,
                    r13_15Only: info.tier == .ac12 || info.tier == .ac15)
                if merged.hasError { report.failedRecords += 1; continue }
                blockHeaders.append((common.common.handle, data))
                report.decodedBlocks += 1
            case DWGObjectType.style:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let style = DWGTableDecoders.readTextStyle(merged, r2007Plus: reader.r2007Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                textStyles[style.name] = CADTextStyle(
                    name: style.name, fontFile: style.fontFile)
                styleNameByHandle[handle] = style.name
            case DWGObjectType.dimstyle:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let styleName = merged.readVariableText()
                if merged.hasError { report.failedRecords += 1; continue }
                dimStyleNameByHandle[handle] = styleName
            case 20, 21, 22, 23, 24, 25, 26:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                let data = DWGEntityDecoders.readDimension(merged, typeCode: type)
                if merged.hasError { report.failedRecords += 1; continue }
                dimensions.append((common, type, data))
            case DWGObjectType.leader:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                let data = DWGEntityDecoders.readLeader(
                    merged, r13_14Only: info.tier == .ac12,
                    r2010Plus: reader.r2010Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                leaders.append((common, data))
            case DWGObjectType.polyline2D:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                let header = DWGEntityDecoders.readPolyline2DHeader(
                    merged, r2004Plus: reader.r2004Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                polylines2D.append((common, header.flags, header.elevation, header.startWidth, header.endWidth))
            case DWGObjectType.vertex2D:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                var vertex = DWGEntityDecoders.readVertex2D(merged, r2010Plus: reader.r2010Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                vertex.position = yflip(vertex.position)
                vertex.bulge = -vertex.bulge
                vertices2DByOwner[common.ownerHandle, default: []].append(vertex)
            case DWGObjectType.polyline3D:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                let closedFlag = DWGEntityDecoders.readPolyline3DHeader(
                    merged, r2004Plus: reader.r2004Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                polylines3D.append((common, closedFlag))
            case DWGObjectType.vertex3D:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                let pos = DWGEntityDecoders.readVertex3D(merged)
                if merged.hasError { report.failedRecords += 1; continue }
                vertices3DByOwner[common.ownerHandle, default: []].append(yflip(pos))
            case DWGObjectType.insert, DWGObjectType.minsert:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                let data = DWGEntityDecoders.readInsert(
                    merged, r13_14Only: info.tier == .ac12, r2004Plus: reader.r2004Plus)
                if type == DWGObjectType.minsert {
                    _ = merged.readBitShort()
                    _ = merged.readBitShort()
                    _ = merged.readBitDouble()
                    _ = merged.readBitDouble()
                }
                if merged.hasError { report.failedRecords += 1; continue }
                inserts.append((common, data))
            case DWGObjectType.attrib:
                let common = reader.readCommonEntityData(reader: merged, typeCode: type)
                let attrib = DWGEntityDecoders.readAttrib(
                    merged, r13_14Only: info.tier == .ac12,
                    r2007Plus: reader.r2007Plus, r2010Plus: reader.r2010Plus,
                    r2018Plus: info.versionString == "AC1032")
                if merged.hasError { report.failedRecords += 1; continue }
                attribsByOwner[common.ownerHandle, default: []].append(attrib)
            case let t where supportedEntities.contains(t):
                let common = reader.readCommonEntityData(reader: merged, typeCode: t)
                let body = decodeEntityBody(type: t, reader: merged, r13_14Only: info.tier == .ac12)
                if merged.hasError { report.failedRecords += 1; continue }
                decoded.append(DWGDecodedEntity(common: common, body: body))
                report.decodedEntities += 1
            default:
                report.skippedByType[type, default: 0] += 1
            }
        }

        // MARK: Layers
        var layers: [Layer] = []
        var layerUUIDByHandle: [UInt64: UUID] = [:]
        for handle in layerOrder {
            guard let data = layerDataByHandle[handle] else { continue }
            let layer = Layer(
                name: data.name,
                isVisible: !data.off,
                isFrozen: data.frozen,
                freezeInNewViewports: data.frozenInNewVP,
                isLocked: data.locked,
                lineWeight: lineWeightMM(index: data.lineWeightIndex),
                color: resolveColor(data.color, layerColor: nil) ?? .white,
                isPlottable: data.plottable)
            layers.append(layer)
            layerUUIDByHandle[handle] = layer.handle
        }
        if !layers.contains(where: { $0.name == "0" }) {
            layers.insert(Layer(name: "0"), at: 0)
        }
        let layer0 = layers.first(where: { $0.name == "0" })!

        // MARK: Model/paper determination
        func headerHandle(namedPrefix prefix: String) -> UInt64? {
            blockHeaders.first {
                $0.data.name.uppercased().hasPrefix(prefix)
            }?.handle
        }
        let modelHandle = headerHandle(namedPrefix: "*MODEL_SPACE")
            ?? blockControl?.modelSpace
        var paperHandles = Set(
            blockHeaders.filter { $0.data.name.uppercased().hasPrefix("*PAPER_SPACE") }
                .map(\.handle))
        if let paper = blockControl?.paperSpace, paper != 0 {
            paperHandles.insert(paper)
        }
        let blockHeaderHandles = Set(blockHeaders.map(\.handle))
        var dimensionBlockHandles = Set(
            blockHeaders
                .filter { $0.data.name.uppercased().hasPrefix("*D") }
                .map(\.handle))
        for dimension in dimensions where dimension.data.blockHandle != 0 {
            dimensionBlockHandles.insert(dimension.data.blockHandle)
        }
        let defpointsLayerHandles = Set(
            layerDataByHandle.compactMap { handle, data in
                LayerAccess.isDefpointsLayerName(data.name) ? handle : nil
            })

        // MARK: Entities -> model / paper / block geometry
        var modelEntities: [CADEntity] = []
        var paperEntities: [CADEntity] = []
        var blockPrims: [UInt64: [CADPrimitive]] = [:]
        var blockPrimStyles: [UInt64: [Int: CADPrimitiveStyle]] = [:]
        var blockPrimXData: [UInt64: [Int: [String: XDataValue]]] = [:]
        var blockUUIDByHandle: [UInt64: UUID] = [:]
        for header in blockHeaders { blockUUIDByHandle[header.handle] = UUID() }

        func place(
            _ prims: [CADPrimitive],
            common: DWGEntityCommon,
            polylineWidth: Double? = nil,
            isDimensionDefpoint: Bool = false,
            makeEntity: (UUID, [CADPrimitive]) -> CADEntity
        ) {
            let layerID = layerUUIDByHandle[common.layerHandle] ?? layer0.handle
            let layerColor = layers.first(where: { $0.handle == layerID })?.color
            let colored = prims.map {
                recolor($0, entityColor: common.color, layerColor: layerColor)
            }
            let mode = common.entityMode
            let owner = common.ownerHandle
            let isPaper = mode == 1 || (mode == 0 && paperHandles.contains(owner))
            let isModel = mode == 2 || (mode == 0 && owner == modelHandle)
            if isPaper || isModel || (mode == 0 && !blockHeaderHandles.contains(owner)) {
                var entity = makeEntity(layerID, colored)
                if common.lineWeight < 24 {
                    entity.xdata["dxf.lineWeight"] = .double(lineWeightMM(index: common.lineWeight))
                }
                if let pw = polylineWidth, pw > 1e-12 {
                    entity.xdata["dxf.polylineWidth"] = .double(pw)
                }
                if isPaper {
                    paperEntities.append(entity)
                } else {
                    modelEntities.append(entity)
                }
            } else {
                let startIndex = blockPrims[owner, default: []].count
                blockPrims[owner, default: []].append(contentsOf: colored)
                if isDimensionDefpoint {
                    let defpointsLayerName = layerDataByHandle[common.layerHandle]?.name ?? "Defpoints"
                    let isByBlock: Bool = {
                        if case .byBlock = common.color { return true }
                        return false
                    }()
                    for offset in 0..<colored.count {
                        blockPrimStyles[owner, default: [:]][startIndex + offset] = CADPrimitiveStyle(
                            layerName: defpointsLayerName,
                            isColorByBlock: isByBlock)
                        blockPrimXData[owner, default: [:]][startIndex + offset] = [
                            "dxf.dimensionDefpoint": .int(1)
                        ]
                    }
                }
            }
        }

        // Leader annotations are fused into the leader entity (mirrors the
        // DXF importer's attachedLeaderAnnotations suppression).
        let leaderAnnotationHandles = Set(leaders.map(\.data.annotationHandle)).subtracting([0])
        var annotationTextByHandle: [UInt64: (value: String, position: Vector3)] = [:]
        for entity in decoded where leaderAnnotationHandles.contains(entity.common.common.handle) {
            switch entity.body {
            case .text(let text):
                annotationTextByHandle[entity.common.common.handle] =
                    (text.value, yflip(text.insertionPoint))
            case .mtext(let mtext):
                annotationTextByHandle[entity.common.common.handle] =
                    (mtext.value, yflip(mtext.insertionPoint))
            default: break
            }
        }

        for entity in decoded {
            if leaderAnnotationHandles.contains(entity.common.common.handle) { continue }
            let prims = primsForBody(entity.body, styleNameByHandle: styleNameByHandle)
            let isPointBody = !prims.isEmpty && prims.allSatisfy {
                if case .point = $0 { return true }
                return false
            }
            let isDimDefpoint = Self.isDimensionDefpointsPoint(
                isPointBody: isPointBody,
                entityMode: entity.common.entityMode,
                ownerHandle: entity.common.ownerHandle,
                layerHandle: entity.common.layerHandle,
                dimensionBlockHandles: dimensionBlockHandles,
                defpointsLayerHandles: defpointsLayerHandles)
            place(
                prims,
                common: entity.common,
                polylineWidth: entity.body.polylineWidth,
                isDimensionDefpoint: isDimDefpoint
            ) { layerID, colored in
                CADEntity(layerID: layerID, localGeometry: colored)
            }
        }

        for polyline in polylines2D {
            let handle = polyline.common.common.handle
            var vertices = vertices2DByOwner[handle] ?? []
            guard !vertices.isEmpty else { continue }
            let hasVertexWidths = vertices.contains { $0.startWidth > 1e-12 || $0.endWidth > 1e-12 }
            let defaultStart = abs(polyline.startWidth)
            let defaultEnd = abs(polyline.endWidth)
            let defaultMax = max(defaultStart, defaultEnd)
            let polylineWidth: Double?
            if hasVertexWidths {
                let vertexMax = vertices.reduce(0.0) { max($0, max(abs($1.startWidth), abs($1.endWidth))) }
                let combined = max(defaultMax, vertexMax)
                polylineWidth = combined > 1e-12 ? combined : nil
            } else if defaultMax > 1e-12 {
                if abs(defaultStart - defaultEnd) > 1e-12 {
                    for i in vertices.indices {
                        vertices[i].startWidth = defaultStart
                        vertices[i].endWidth = defaultEnd
                    }
                }
                polylineWidth = defaultMax
            } else {
                polylineWidth = nil
            }
            let path = CADPolyline(
                vertices: vertices, isClosed: polyline.flags & 0x01 != 0,
                lineTypeGenerationEnabled: polyline.flags & 0x80 != 0)
            place([.polyline(path: path)], common: polyline.common, polylineWidth: polylineWidth) { layerID, colored in
                CADEntity(layerID: layerID, localGeometry: colored)
            }
        }
        for polyline in polylines3D {
            let handle = polyline.common.common.handle
            let points = vertices3DByOwner[handle] ?? []
            guard !points.isEmpty else { continue }
            let path = CADPolyline(points: points, isClosed: polyline.closedFlag & 1 != 0)
            place([.polyline(path: path)], common: polyline.common) { layerID, colored in
                CADEntity(layerID: layerID, localGeometry: colored)
            }
        }

        var blocks: [CADBlock] = []
        var blockBaseByHandle: [UInt64: Vector3] = [:]
        for header in blockHeaders {
            let upper = header.data.name.uppercased()
            if upper.hasPrefix("*MODEL_SPACE") || upper.hasPrefix("*PAPER_SPACE") { continue }
            let name = header.data.name.isEmpty ? "Block_\(header.handle)" : header.data.name
            let base = yflip(header.data.basePoint)
            blockBaseByHandle[header.handle] = base
            let geometry = (blockPrims[header.handle] ?? []).map { translatePrim($0, byNegating: base) }
            blocks.append(CADBlock(
                handle: blockUUIDByHandle[header.handle] ?? UUID(),
                name: name,
                geometry: geometry,
                primitiveStyles: blockPrimStyles[header.handle] ?? [:],
                primitiveXData: blockPrimXData[header.handle] ?? [:]))
        }

        for insert in inserts {
            guard let blockID = blockUUIDByHandle[insert.data.blockHandle],
                  let block = blocks.first(where: { $0.handle == blockID }) else { continue }
            let values: [String: CADAttributeValue] = Dictionary(
                (attribsByOwner[insert.common.common.handle] ?? []).map {
                    ($0.tag.uppercased(), CADAttributeValue(value: $0.text.value))
                }, uniquingKeysWith: { first, _ in first })
            place([], common: insert.common) { layerID, _ in
                CADEntity(
                    layerID: layerID, blockID: blockID,
                    transform: insertTransform(insert.data),
                    attributeValues: values,
                    localBoundingBox: block.localBoundingBox)
            }
        }

        for dimension in dimensions {
            let metadata = dimensionMetadata(
                typeCode: dimension.typeCode, data: dimension.data,
                styleName: dimStyleNameByHandle[dimension.data.dimstyleHandle] ?? "STANDARD")
            let insOffset = yflip(dimension.data.insertionPoint)
            let dimTransform: Transform3D = (abs(insOffset.x) > 1e-12
                || abs(insOffset.y) > 1e-12)
                ? .translated(by: insOffset)
                : .identity
            let owner = dimension.common.ownerHandle
            let mode = dimension.common.entityMode
            let isBlockOwned = mode == 0
                && !paperHandles.contains(owner)
                && owner != modelHandle
                && blockHeaderHandles.contains(owner)
            if isBlockOwned,
               let ownerUUID = blockUUIDByHandle[owner],
               let ownerIndex = blocks.firstIndex(where: { $0.handle == ownerUUID }),
               let blockID = blockUUIDByHandle[dimension.data.blockHandle],
               let dimBlock = blocks.first(where: { $0.handle == blockID }) {
                let dimBase = blockBaseByHandle[dimension.data.blockHandle] ?? .zero
                let ownerBase = blockBaseByHandle[owner] ?? .zero
                let netShift = insOffset + dimBase - ownerBase
                let layerID = layerUUIDByHandle[dimension.common.layerHandle] ?? layer0.handle
                let layerColor = layers.first(where: { $0.handle == layerID })?.color
                let shifted = dimBlock.geometry.map { prim in
                    let recolored = recolor(prim, entityColor: dimension.common.color, layerColor: layerColor)
                    return translatePrim(recolored, byNegating: Vector3(x: -netShift.x, y: -netShift.y, z: -netShift.z))
                }
                let baseIndex = blocks[ownerIndex].geometry.count
                blocks[ownerIndex].geometry.append(contentsOf: shifted)
                for (idx, style) in dimBlock.primitiveStyles {
                    blocks[ownerIndex].primitiveStyles[baseIndex + idx] = style
                }
                for (idx, xd) in dimBlock.primitiveXData {
                    blocks[ownerIndex].primitiveXData[baseIndex + idx] = xd
                }
                blocks[ownerIndex].updateBoundingBox()
                continue
            }
            place([], common: dimension.common) { layerID, _ in
                if let blockID = blockUUIDByHandle[dimension.data.blockHandle],
                   let block = blocks.first(where: { $0.handle == blockID }) {
                    return CADEntity(
                        layerID: layerID, blockID: blockID,
                        dimensionMetadata: CADDimensionMetadataBox(metadata),
                        transform: dimTransform,
                        localBoundingBox: block.localBoundingBox)
                }
                return CADEntity(
                    layerID: layerID,
                    localGeometry: [.line(
                        start: metadata.defPoint, end: metadata.textMidpoint)],
                    dimensionMetadata: CADDimensionMetadataBox(metadata))
            }
        }

        for leader in leaders {
            let data = leader.data
            let annotation = annotationTextByHandle[data.annotationHandle]
            let vertices = data.vertices.map(yflip)
            let arrowSize = data.dimasz > 1e-9
                ? data.dimasz
                : (data.textHeight > 1e-9 ? data.textHeight : 0.18)
            let style = CADLeaderStyle(
                name: dimStyleNameByHandle[data.dimstyleHandle] ?? "Standard",
                arrowEnabled: data.arrowheadOn,
                arrowSize: arrowSize,
                textHeight: data.textHeight > 0 ? data.textHeight : 2.5)
            let leaderData = CADLeaderData(
                styleName: style.name,
                branches: [CADLeaderBranch(vertices: vertices)],
                contentType: annotation != nil ? .mtext : .none,
                text: annotation?.value ?? "",
                contentPosition: annotation?.position ?? vertices.last ?? .zero,
                textWidth: data.textWidth > 0 ? data.textWidth : nil,
                isLegacyLeader: true,
                styleOverrides: style)
            let geometry = CADLeaderGeometry.build(
                data: leaderData, style: style,
                blockResolver: { name in
                    blocks.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                })
            let mode = leader.common.entityMode
            let owner = leader.common.ownerHandle
            let isBlockOwned = mode == 0
                && owner != modelHandle
                && !paperHandles.contains(owner)
                && blockHeaderHandles.contains(owner)
            if isBlockOwned,
               let ownerUUID = blockUUIDByHandle[owner],
               let ownerIndex = blocks.firstIndex(where: { $0.handle == ownerUUID }) {
                let ownerBase = blockBaseByHandle[owner] ?? .zero
                let layerID = layerUUIDByHandle[leader.common.layerHandle] ?? layer0.handle
                let layerColor = layers.first(where: { $0.handle == layerID })?.color
                let shifted = geometry.map { prim in
                    let recolored = recolor(prim, entityColor: leader.common.color, layerColor: layerColor)
                    return translatePrim(recolored, byNegating: ownerBase)
                }
                blocks[ownerIndex].geometry.append(contentsOf: shifted)
                blocks[ownerIndex].updateBoundingBox()
                report.decodedEntities += 1
                continue
            }
            place(geometry, common: leader.common) { layerID, colored in
                CADEntity(
                    layerID: layerID, localGeometry: colored,
                    leaderData: CADLeaderDataBox(leaderData))
            }
            report.decodedEntities += 1
        }

        var views: [DXFDrawingView] = [
            DXFDrawingView(name: "Model", kind: .model, entities: modelEntities)
        ]
        if !paperEntities.isEmpty {
            views.append(DXFDrawingView(name: "Layout1", kind: .sheet, entities: paperEntities))
        }

        if textStyles.isEmpty { textStyles = ["Standard": .standard] }
        let result = DXFImportResult(
            layers: layers, blocks: blocks, entities: modelEntities,
            textStyles: textStyles, linetypePatterns: [:],
            dimensionStyles: ["Standard": .default],
            views: views)
        return (result, report)
    }

    // MARK: - Entity bodies -> primitives (DXF Y-flip conventions)

    private static func yflip(_ v: Vector3) -> Vector3 {
        Vector3(x: v.x, y: -v.y, z: v.z)
    }

    private static func resolveColor(_ color: DWGColorValue, layerColor: ColorRGBA?) -> ColorRGBA? {
        switch color {
        case .byLayer: return layerColor
        case .byBlock, .none: return nil
        case .index(let i): return DXFColorTable.aciToRGBA(Int32(i), color24: 0)
        case .rgb(let r, let g, let b): return ColorRGBA(r: r, g: g, b: b, a: 255)
        case .trueColor(let packed):
            return ColorRGBA(
                r: UInt8((packed >> 16) & 0xFF),
                g: UInt8((packed >> 8) & 0xFF),
                b: UInt8(packed & 0xFF), a: 255)
        }
    }

    private static func recolor(
        _ prim: CADPrimitive, entityColor: DWGColorValue, layerColor: ColorRGBA?
    ) -> CADPrimitive {
        // Primitives were built with nil color; attach the resolved one.
        let resolved = resolveColor(entityColor, layerColor: layerColor)
        guard let resolved else { return prim }
        switch prim {
        case .point(let p, _): return .point(position: p, color: resolved)
        case .line(let s, let e, _): return .line(start: s, end: e, color: resolved)
        case .circle(let c, let r, _): return .circle(center: c, radius: r, color: resolved)
        case .arc(let c, let r, let s, let e, _):
            return .arc(center: c, radius: r, startAngle: s, endAngle: e, color: resolved)
        case .ellipse(let c, let m, let ratio, _):
            return .ellipse(center: c, majorAxis: m, minorRatio: ratio, color: resolved)
        case .polyline(let path, _):
            if path.isHatchBoundaryCarrier { return prim }
            return .polyline(path: path, color: resolved)
        case .polygon(let points, _): return .polygon(points: points, color: resolved)
        case .fillPolygon(let points, _): return .fillPolygon(points: points, color: resolved)
        case .spline(let controls, let knots, let degree, let weights, _):
            return .spline(controlPoints: controls, knots: knots, degree: degree, weights: weights, color: resolved)
        case .text(let pos, let text, let h, let rot, let style, let ah, let av, let w, _):
            return .text(position: pos, text: text, height: h, rotation: rot,
                         style: style, alignH: ah, alignV: av, mtextWidth: w, color: resolved)
        case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, _, let bg):
            return .hatchPath(boundary: boundary, holes: holes, pattern: pattern,
                              scale: scale, angle: angle, color: resolved, backgroundColor: bg)
        case .ray(let s, let d, _): return .ray(start: s, direction: d, color: resolved)
        case .xline(let p, let d, _): return .xline(point: p, direction: d, color: resolved)
        default: return prim
        }
    }

    internal static func isDimensionDefpointsPoint(
        isPointBody: Bool,
        entityMode: UInt8,
        ownerHandle: UInt64,
        layerHandle: UInt64,
        dimensionBlockHandles: Set<UInt64>,
        defpointsLayerHandles: Set<UInt64>
    ) -> Bool {
        isPointBody
            && entityMode == 0
            && dimensionBlockHandles.contains(ownerHandle)
            && defpointsLayerHandles.contains(layerHandle)
    }

    internal static func lineWeightMM(index: UInt8) -> Double {
        let table: [Double] = [
            0, 0.05, 0.09, 0.13, 0.15, 0.18, 0.20, 0.25, 0.30, 0.35,
            0.40, 0.50, 0.53, 0.60, 0.70, 0.80, 0.90, 1.00, 1.06, 1.20,
            1.40, 1.58, 2.00, 2.11,
        ]
        return Int(index) < table.count ? table[Int(index)] : 0.25
    }

    private static func dimensionMetadata(
        typeCode: Int16, data: DWGDimensionData, styleName: String
    ) -> CADDimensionMetadata {
        let kind: CADDimensionType
        switch typeCode {
        case 21: kind = .linearOrRotated
        case 22: kind = .aligned
        case 24: kind = .angular
        case 23: kind = .angular3Point
        case 26: kind = .diameter
        case 25: kind = .radius
        default: kind = .ordinate
        }
        var flags = 0
        if data.flagsByte & 0x40 != 0 { flags |= 128 }
        if data.isOrdinateX { flags |= 64 }
        let text = data.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rotation: Double
        if kind == .aligned {
            let a = yflip(data.first)
            let b = yflip(data.second)
            rotation = atan2(b.y - a.y, b.x - a.x)
        } else {
            rotation = -data.rotation
        }
        // Radius/diameter store centre and chord point in different
        // slots than the generic layout (mirrors DXFImporter's mapping).
        let defPoint: Vector3
        let defPoint2: Vector3
        let defPoint3: Vector3?
        switch kind {
        case .radius:
            defPoint = yflip(data.definition)
            defPoint2 = yflip(data.vertex)
            defPoint3 = nil
        case .diameter:
            defPoint = yflip(data.vertex)
            defPoint2 = yflip(data.definition)
            defPoint3 = nil
        default:
            defPoint = yflip(data.definition)
            defPoint2 = yflip(data.first)
            defPoint3 = yflip(data.second)
        }
        return CADDimensionMetadata(
            styleName: styleName.isEmpty ? "STANDARD" : styleName,
            type: kind,
            measurement: data.actualMeasurement.isFinite ? data.actualMeasurement : 0,
            defPoint: defPoint,
            defPoint2: defPoint2,
            defPoint3: defPoint3,
            defPoint4: yflip(data.vertex),
            defPoint5: yflip(data.arcPoint),
            textMidpoint: yflip(data.textMiddlePoint),
            textOverride: text.isEmpty || text == "<>" ? nil : data.text,
            rotationAngle: rotation,
            textRotationAngle: -data.textRotation,
            flags: flags)
    }

    private static func primsForBody(
        _ body: DWGDecodedEntity.Body, styleNameByHandle: [UInt64: String]
    ) -> [CADPrimitive] {
        switch body {
        case .prims(let prims), .lwpolyline(let prims, _):
            return prims
        case .text(let text):
            let cleaned = text.value.replacingOccurrences(of: "\\P", with: "\n")
            guard !cleaned.isEmpty else { return [] }
            let useAlignment = text.horizontalAlignment != 0 || text.verticalAlignment != 0
            let pos = yflip(useAlignment ? text.alignmentPoint : text.insertionPoint)
            return [.text(
                position: pos, text: cleaned,
                height: text.height > 0 ? text.height : 2.5,
                rotation: -text.rotation,
                style: styleNameByHandle[text.styleHandle],
                alignH: Int(text.horizontalAlignment),
                alignV: Int(text.verticalAlignment),
                mtextWidth: nil)]
        case .mtext(let mtext):
            let cleaned = mtext.value.replacingOccurrences(of: "\\P", with: "\n")
            guard !cleaned.isEmpty else { return [] }
            let alignH: Int
            switch mtext.attachmentPoint {
            case 1, 4, 7: alignH = 0
            case 2, 5, 8: alignH = 1
            case 3, 6, 9: alignH = 2
            default: alignH = 0
            }
            let alignV: Int
            switch mtext.attachmentPoint {
            case 1...3: alignV = 3
            case 4...6: alignV = 2
            case 7...9: alignV = 1
            default: alignV = 3
            }
            return [.text(
                position: yflip(mtext.insertionPoint), text: cleaned,
                height: mtext.height > 0 ? mtext.height : 2.5,
                rotation: atan2(-mtext.xDirection.y, mtext.xDirection.x),
                style: styleNameByHandle[mtext.styleHandle],
                alignH: alignH, alignV: alignV,
                mtextWidth: mtext.rectangleWidth > 0 ? mtext.rectangleWidth : nil)]
        }
    }

    /// Rebase block geometry to the block base point (DXF rebase-at-import).
    private static func translatePrim(_ prim: CADPrimitive, byNegating base: Vector3) -> CADPrimitive {
        guard base.x != 0 || base.y != 0 || base.z != 0 else { return prim }
        func shift(_ v: Vector3) -> Vector3 {
            Vector3(x: v.x - base.x, y: v.y - base.y, z: v.z - base.z)
        }
        switch prim {
        case .point(let p, let c): return .point(position: shift(p), color: c)
        case .line(let s, let e, let c): return .line(start: shift(s), end: shift(e), color: c)
        case .circle(let c, let r, let col): return .circle(center: shift(c), radius: r, color: col)
        case .arc(let c, let r, let s, let e, let col):
            return .arc(center: shift(c), radius: r, startAngle: s, endAngle: e, color: col)
        case .ellipse(let c, let m, let ratio, let col):
            return .ellipse(center: shift(c), majorAxis: m, minorRatio: ratio, color: col)
        case .polyline(let path, let col):
            var moved = path
            moved.vertices = path.vertices.map { v in
                var vertex = v
                vertex.position = shift(v.position)
                return vertex
            }
            return .polyline(path: moved, color: col)
        case .polygon(let points, let col): return .polygon(points: points.map(shift), color: col)
        case .fillPolygon(let points, let col): return .fillPolygon(points: points.map(shift), color: col)
        case .spline(let controls, let knots, let degree, let weights, let col):
            return .spline(controlPoints: controls.map(shift), knots: knots, degree: degree, weights: weights, color: col)
        case .ray(let s, let d, let col): return .ray(start: shift(s), direction: d, color: col)
        case .xline(let p, let d, let col): return .xline(point: shift(p), direction: d, color: col)
        case .text(let pos, let text, let h, let rot, let style, let ah, let av, let w, let col):
            return .text(position: shift(pos), text: text, height: h, rotation: rot,
                         style: style, alignH: ah, alignV: av, mtextWidth: w, color: col)
        default: return prim
        }
    }

    private static func insertTransform(_ insert: DWGInsertData) -> Transform3D {
        let sx = insert.xScale == 0 ? 1.0 : insert.xScale
        let sy = insert.yScale == 0 ? 1.0 : insert.yScale
        let sz = insert.zScale == 0 ? 1.0 : insert.zScale
        let mirrored = abs(insert.normal.x) < 0.015625
            && abs(insert.normal.y) < 0.015625 && insert.normal.z < 0
        let insertion: Vector3
        let rotation: Double
        let scaleVector: Vector3
        if mirrored {
            insertion = Vector3(
                x: -insert.insertPoint.x, y: -insert.insertPoint.y, z: -insert.insertPoint.z)
            rotation = insert.rotation + .pi
            scaleVector = Vector3(x: sx, y: -sy, z: sz)
        } else {
            insertion = yflip(insert.insertPoint)
            rotation = -insert.rotation
            scaleVector = Vector3(x: sx, y: sy, z: sz)
        }
        return Transform3D.translated(by: insertion)
            .multiplying(by: .rotated(by: rotation))
            .multiplying(by: .scaled(by: scaleVector))
    }

    private static func decodeEntityBody(
        type: Int16, reader: DWGMergedReader, r13_14Only: Bool
    ) -> DWGDecodedEntity.Body {
        switch type {
        case DWGObjectType.point:
            let location = DWGEntityDecoders.readPoint(reader)
            return .prims([.point(position: yflip(location))])
        case DWGObjectType.line:
            let line = DWGEntityDecoders.readLine(reader, r13_14Only: r13_14Only)
            return .prims([.line(start: yflip(line.start), end: yflip(line.end))])
        case DWGObjectType.circle:
            let circle = DWGEntityDecoders.readCircle(reader)
            return .prims([.circle(center: yflip(circle.center), radius: circle.radius)])
        case DWGObjectType.arc:
            let arc = DWGEntityDecoders.readArc(reader)
            return .prims([.arc(
                center: yflip(arc.center), radius: arc.radius,
                startAngle: -arc.endAngle, endAngle: -arc.startAngle)])
        case DWGObjectType.solid:
            let corners = DWGEntityDecoders.readSolid(reader)
            return .prims([.fillPolygon(points: corners.map(yflip))])
        case DWGObjectType.face3D:
            let corners = DWGEntityDecoders.readFace3D(reader, r13_14Only: r13_14Only)
            return .prims([.polygon(points: corners.map(yflip))])
        case DWGObjectType.spline:
            let spline = DWGEntityDecoders.readSpline(reader, r2013Plus: reader.main.isAtLeast("AC1027"))
            if !spline.controlPoints.isEmpty {
                return .prims([.spline(
                    controlPoints: spline.controlPoints.map(yflip),
                    knots: spline.knots, degree: spline.degree,
                    weights: spline.weights)])
            }
            return .prims([.polyline(points: spline.fitPoints.map(yflip))])
        case DWGObjectType.text:
            return .text(DWGEntityDecoders.readText(reader, r13_14Only: r13_14Only))
        case DWGObjectType.mtext:
            return .mtext(DWGEntityDecoders.readMText(
                reader, r2000Plus: reader.main.isAtLeast("AC1015"),
                r2004Plus: reader.main.isAtLeast("AC1018"),
                r2007Plus: reader.main.isAtLeast("AC1021"),
                r2018Plus: reader.main.isAtLeast("AC1032")))
        case DWGObjectType.hatch:
            let hatch = DWGEntityDecoders.readHatch(
                reader, r2004Plus: reader.main.isAtLeast("AC1018"),
                r2010Plus: reader.main.isAtLeast("AC1024"))
            guard !hatch.loops.isEmpty else { return .prims([]) }
            func flippedLoop(_ loop: CADPolyline) -> CADPolyline {
                CADPolyline(
                    vertices: loop.vertices.map { v in
                        CADPolylineVertex(
                            position: yflip(v.position), bulge: -v.bulge,
                            startWidth: v.startWidth, endWidth: v.endWidth)
                    },
                    isClosed: loop.isClosed,
                    hatchLoopType: loop.hatchLoopType)
            }
            let flippedLoops = hatch.loops.map(flippedLoop)
            let (regions, didSubtractTextbox) = DXFEntityConverter.classifyHatchPathRegionsWithExclusionStatus(
                paths: flippedLoops,
                islandStyle: hatch.style,
                requireClosed: true)
            guard !regions.isEmpty else { return .prims([]) }
            let pattern = hatch.isSolid ? "SOLID" : hatch.patternName
            var prims: [CADPrimitive] = regions.map { region in
                .hatchPath(
                    boundary: region.outer,
                    holes: region.holes,
                    pattern: pattern,
                    scale: hatch.patternScale,
                    angle: -hatch.patternAngle)
            }
            if hatch.style != 0 || didSubtractTextbox {
                for sourcePath in flippedLoops {
                    var carrier = sourcePath
                    carrier.isHatchBoundaryCarrier = true
                    prims.append(.polyline(path: carrier, color: .transparent))
                }
            }
            return .prims(prims)
        case DWGObjectType.lwpolyline:
            let lw = DWGEntityDecoders.readLWPolyline(reader, r13_14Only: r13_14Only)
            if lw.vertices.isEmpty { return .prims([]) }
            if lw.vertices.count == 1 {
                return .prims([.point(position: yflip(lw.vertices[0].position))])
            }
            let path = CADPolyline(
                vertices: lw.vertices.map { v in
                    CADPolylineVertex(
                        position: yflip(v.position), bulge: -v.bulge,
                        startWidth: v.startWidth, endWidth: v.endWidth)
                },
                isClosed: lw.isClosed,
                lineTypeGenerationEnabled: lw.flags & 0x100 != 0)
            let vertexMaxWidth = lw.vertices.reduce(0.0) {
                max($0, max(abs($1.startWidth), abs($1.endWidth)))
            }
            let displayWidth = max(abs(lw.constantWidth), vertexMaxWidth)
            return .lwpolyline(
                [.polyline(path: path)],
                width: displayWidth > 1e-12 ? displayWidth : nil)
        case DWGObjectType.ellipse:
            let el = DWGEntityDecoders.readEllipse(reader)
            let major = Vector3(x: el.majorAxis.x, y: -el.majorAxis.y, z: el.majorAxis.z)
            let span = el.endParameter - el.startParameter
            if abs(span) >= 2 * .pi - 1e-9 || span == 0 {
                return .prims([.ellipse(center: yflip(el.center), majorAxis: major, minorRatio: el.minorRatio)])
            }
            // Partial ellipse: tessellate (DXF path uses a spline).
            let n = el.normal
            let majorLen = el.majorAxis.magnitude
            guard majorLen > 1e-12 else { return .prims([.point(position: yflip(el.center))]) }
            var minor = Vector3(
                x: n.y * el.majorAxis.z - n.z * el.majorAxis.y,
                y: n.z * el.majorAxis.x - n.x * el.majorAxis.z,
                z: n.x * el.majorAxis.y - n.y * el.majorAxis.x)
            let minorLen = minor.magnitude
            if minorLen > 1e-12 {
                let scale = el.minorRatio * majorLen / minorLen
                minor = Vector3(x: minor.x * scale, y: minor.y * scale, z: minor.z * scale)
            }
            let segments = max(8, Int(abs(span) / (.pi / 16)))
            var points: [Vector3] = []
            for i in 0...segments {
                let t = el.startParameter + span * Double(i) / Double(segments)
                let p = Vector3(
                    x: el.center.x + el.majorAxis.x * cos(t) + minor.x * sin(t),
                    y: el.center.y + el.majorAxis.y * cos(t) + minor.y * sin(t),
                    z: el.center.z + el.majorAxis.z * cos(t) + minor.z * sin(t))
                points.append(yflip(p))
            }
            return .prims([.polyline(points: points)])
        case DWGObjectType.ray:
            let ray = DWGEntityDecoders.readRayOrXline(reader)
            return .prims([.ray(start: yflip(ray.base), direction: yflip(ray.direction))])
        case DWGObjectType.xline:
            let xline = DWGEntityDecoders.readRayOrXline(reader)
            return .prims([.xline(point: yflip(xline.base), direction: yflip(xline.direction))])
        default:
            return .prims([])
        }
    }
}
