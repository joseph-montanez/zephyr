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
    /// Records whose self handle decoded from the record stream did
    /// not match the AcDb:Handles map key used to locate them. The
    /// map key wins (it is what every other record references).
    public var handleMismatches: Int = 0
    /// Entities carrying the DWG invisible flag. Counted so a file
    /// that relies on it is diagnosable; placement is unchanged.
    public var invisibleEntities: Int = 0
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

        /// Per-entity text layout keys the renderer consumes, mirroring
        /// DXFImporter's textImportXData (width factor, oblique,
        /// generation flags, fit width, MTEXT formatting payload).
        func textXData(styleNameByHandle: [UInt64: String]) -> [String: XDataValue] {
            switch self {
            case .text(let text):
                // Mirror DXFImporter.entityStyleXData for TEXT: cleaned
                // display text, always-present layout keys. DWG's
                // data-flag defaults (width factor 1.0, oblique 0) match
                // the DXF absent-group defaults, so the override flags
                // are unconditional exactly like the DXF importer.
                var xdata: [String: XDataValue] = [
                    "dxf.text": .string(DXFEntityConverter.cleanTextFormatting(
                        text.value, entityType: .tEXT)),
                    "dxf.textEntityType": .string("TEXT"),
                    "dxf.textHeight": .double(text.height),
                    "dxf.textHeightOverride": .int(1),
                    "dxf.alignH": .int(Int(text.horizontalAlignment)),
                    "dxf.alignV": .int(Int(text.verticalAlignment)),
                    "dxf.textWidthScale": .double(text.widthFactor ?? 1.0),
                    "dxf.textWidthScaleOverride": .int(1),
                    "dxf.textOblique": .double((text.oblique ?? 0) * 180.0 / .pi),
                    "dxf.textObliqueOverride": .int(1),
                    "dxf.textGenerationFlags": .int(Int(text.generationFlags)),
                ]
                if let style = styleNameByHandle[text.styleHandle] {
                    xdata["dxf.textStyle"] = .string(style)
                }
                if text.horizontalAlignment == 3 || text.horizontalAlignment == 5 {
                    let span = text.alignmentPoint.distance(to: text.insertionPoint)
                    if span > 1e-12 {
                        xdata["dxf.textFitWidth"] = .double(span)
                    }
                }
                return xdata
            case .mtext(let mtext):
                // Mirror DXFImporter.entityStyleXData for MTEXT: alignH/V
                // decomposed from the attachment point, group-71 value
                // carried in dxf.textGenerationFlags, group-41 rectangle
                // width in both width keys, raw string in dxf.mtextRaw.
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
                var xdata: [String: XDataValue] = [
                    "dxf.text": .string(DXFEntityConverter.cleanTextFormatting(
                        mtext.value, entityType: .mTEXT)),
                    "dxf.textEntityType": .string("MTEXT"),
                    "dxf.textHeight": .double(mtext.height),
                    "dxf.textHeightOverride": .int(1),
                    "dxf.alignH": .int(alignH),
                    "dxf.alignV": .int(alignV),
                    "dxf.textWidthScale": .double(mtext.rectangleWidth),
                    "dxf.textOblique": .double(0),
                    "dxf.textGenerationFlags": .int(Int(mtext.attachmentPoint)),
                    "dxf.mtextRaw": .string(mtext.value),
                    "dxf.mtextWidth": .double(mtext.rectangleWidth),
                    "dxf.mtextLineSpacing": .double(mtext.lineSpacingFactor),
                    "dxf.mtextLineSpacingStyle": .int(Int(mtext.lineSpacingStyle)),
                    "dxf.mtextDirection": .int(Int(mtext.drawingDirection)),
                ]
                if let style = styleNameByHandle[mtext.styleHandle] {
                    xdata["dxf.textStyle"] = .string(style)
                }
                let formatted = MTEXTFormatter.parse(
                    mtext.value,
                    defaultFont: styleNameByHandle[mtext.styleHandle] ?? "STANDARD",
                    defaultHeight: mtext.height > 0 ? mtext.height : 2.5)
                if let data = try? JSONEncoder().encode(formatted),
                   let json = String(data: data, encoding: .utf8) {
                    xdata["dxf.formattedText"] = .string(json)
                }
                return xdata
            default:
                return [:]
            }
        }
    }
}

public enum DWGDocumentBuilder {

    /// Align a record's self handle with the AcDb:Handles map key it
    /// was located by (the handle every cross-reference uses), and
    /// account for the invisible flag in the report.
    private static func normalized(
        _ common: DWGEntityCommon, mapHandle: UInt64,
        report: inout DWGBuildReport
    ) -> DWGEntityCommon {
        var aligned = common
        if aligned.common.handle != mapHandle {
            report.handleMismatches += 1
            aligned.common.handle = mapHandle
        }
        if aligned.invisible { report.invisibleEntities += 1 }
        return aligned
    }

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

        // Class-based record types (>= 500) resolve through the
        // Classes section (e.g. MULTILEADER).
        let classNameByNumber: [Int16: String] = {
            guard let classesData = try? DWGSectionReader.extract(
                bytes: bytes, info: info, name: "AcDb:Classes").data,
                  let entries = try? DWGClassesReader.readClasses(
                    data: classesData, tier: info.tier,
                    dxfVersionRaw: info.versionString,
                    maintenanceVersion: info.maintenanceVersion)
            else { return [:] }
            return Dictionary(
                entries.map { ($0.classNumber, $0.dxfName) },
                uniquingKeysWith: { first, _ in first })
        }()

        // Header variables (AcDb:Header): LTSCALE/PSLTSCALE/
        // INSUNITS/INSBASE/extents drive DXFImportResult fields and
        // entity linetype-scale stamping. Absent or unparsable
        // sections fall back to AutoCAD defaults.
        let headerVars: DWGHeaderVars = {
            guard let headerData = try? DWGSectionReader.extract(
                bytes: bytes, info: info, name: "AcDb:Header").data,
                let vars = DWGHeaderReader.read(
                    sectionData: headerData, tier: info.tier,
                    dxfVersionRaw: info.versionString,
                    maintenanceVersion: info.maintenanceVersion)
            else {
                var defaults = DWGHeaderVars()
                defaults.flags = 0x2000 // $PSTYLEMODE default 1 (CTB)
                return defaults
            }
            return vars
        }()
        let globalLTScale = headerVars.linetypeScale > 0
            ? headerVars.linetypeScale : 1.0

        var report = DWGBuildReport()
        var layerDataByHandle: [UInt64: DWGLayerData] = [:]
        var layerOrder: [UInt64] = []
        var blockControl: (entries: [UInt64], modelSpace: UInt64, paperSpace: UInt64)?
        var blockHeaders: [(handle: UInt64, data: DWGBlockHeaderData)] = []
        var textStyles: [String: CADTextStyle] = [:]
        var styleNameByHandle: [UInt64: String] = [:]
        var linetypePatterns: [String: [Double]] = [:]
        var ltypeNameByHandle: [UInt64: String] = [:]
        var decoded: [DWGDecodedEntity] = []
        var vertices2DByOwner: [UInt64: [CADPolylineVertex]] = [:]
        var vertices3DByOwner: [UInt64: [Vector3]] = [:]
        var polylines2D: [(common: DWGEntityCommon, flags: Int16, elevation: Double, startWidth: Double, endWidth: Double, normal: Vector3)] = []
        var polylines3D: [(common: DWGEntityCommon, closedFlag: UInt8)] = []
        var inserts: [(common: DWGEntityCommon, data: DWGInsertData)] = []
        var attribsByOwner: [UInt64: [(tag: String, text: DWGTextData)]] = [:]
        var attdefsByOwner: [UInt64: [(common: DWGEntityCommon, data: DWGAttDefData)]] = [:]
        var attdefByHandle: [UInt64: DWGAttDefData] = [:]
        var multiLeaders: [(common: DWGEntityCommon, data: DWGEntityDecoders.DWGMultiLeaderData)] = []
        var acadTables: [(common: DWGEntityCommon, data: DWGTableEntityData)] = []
        var tableStylesByHandle: [UInt64: (common: DWGNonEntityCommon, data: DWGTableStyleData)] = [:]
        var cellStyleMapsByHandle: [UInt64: [DWGNamedTableCellStyle]] = [:]
        var layouts: [DWGLayoutData] = []
        var plotSettingsObjects: [DWGLayoutData] = []
        // VIEWPORT entities (type 34) decoded into the DXF-side
        // field carrier so sheet assembly reuses DXFImporter's
        // normalization/projection helpers verbatim. Keyed by
        // owning paper block and by DWG handle (for LAYOUT
        // viewport-list association).
        var sheetViewportEntitiesByBlock: [UInt64: [DXFViewportEntity]] = [:]
        var sheetViewportEntitiesByHandle: [UInt64: DXFViewportEntity] = [:]
        var sheetViewportLayerHandleByHandle: [UInt64: UInt64] = [:]
        var sheetViewportXDataByHandle: [UInt64: [DWGExtendedData]] = [:]
        var appNameByHandle: [UInt64: String] = [:]
        var activeVPort: DWGVPortData?
        var dictionariesByHandle: [UInt64: [(name: String, handle: UInt64)]] = [:]
        var xrecordTextByHandle: [UInt64: String] = [:]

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
        var dimStyleEntries: [DXFDimstyleEntry] = []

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
                let headerCommon = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                if headerCommon.common.handle != handle {
                    report.handleMismatches += 1
                }
                let data = DWGTableDecoders.readBlockHeader(
                    merged, r2000Plus: reader.r2000Plus,
                    r2004Plus: reader.r2004Plus, r2007Plus: reader.r2007Plus,
                    r13_15Only: info.tier == .ac12 || info.tier == .ac15)
                if merged.hasError { report.failedRecords += 1; continue }
                blockHeaders.append((handle, data))
                report.decodedBlocks += 1
            case DWGObjectType.style:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let style = DWGTableDecoders.readTextStyle(merged, r2007Plus: reader.r2007Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                textStyles[style.name] = CADTextStyle(
                    name: style.name,
                    fontFile: style.fontFile.isEmpty ? "simplex.shx" : style.fontFile,
                    bigFontFile: style.bigFontFile,
                    fixedHeight: style.height,
                    widthFactor: style.widthFactor == 0 ? 1 : style.widthFactor,
                    obliqueAngle: style.obliqueAngle * 180.0 / .pi
                ).normalized
                styleNameByHandle[handle] = style.name
            case DWGObjectType.ltype:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let ltype = DWGTableDecoders.readLineType(
                    merged, r2007Plus: reader.r2007Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                let key = ltype.name
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .uppercased()
                if !key.isEmpty { linetypePatterns[key] = ltype.path }
                ltypeNameByHandle[handle] = ltype.name
            case DWGObjectType.appid:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let appName = merged.readVariableText()
                if merged.hasError { report.failedRecords += 1; continue }
                appNameByHandle[handle] = appName
            case DWGObjectType.viewport:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let viewport = DWGTableDecoders.readViewport(
                    merged, r2000Plus: reader.r2000Plus,
                    r2004Plus: reader.r2004Plus, r2007Plus: reader.r2007Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                // Layer name resolved at sheet assembly (layer
                // records may follow this record in offset order).
                sheetViewportLayerHandleByHandle[handle] = common.layerHandle
                if !common.common.extendedData.isEmpty {
                    sheetViewportXDataByHandle[handle] = common.common.extendedData
                }
                viewport.handle = UInt32(clamping: handle)
                viewport.space = 1
                // Model-space tiled viewports (mode 2) are not
                // sheet viewports; paper ones associate at assembly.
                if common.entityMode != 2 {
                    let owner = common.ownerHandle
                    if common.entityMode == 0, owner != 0 {
                        sheetViewportEntitiesByBlock[owner, default: []].append(viewport)
                    }
                    sheetViewportEntitiesByHandle[handle] = viewport
                }
                report.decodedEntities += 1
            case DWGObjectType.vport:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let vport = DWGTableDecoders.readVPort(
                    merged, r2007Plus: reader.r2007Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                if activeVPort == nil,
                   vport.name.caseInsensitiveCompare("*ACTIVE") == .orderedSame {
                    activeVPort = vport
                }
            case let t where t == 82
                || (t >= 500 && classNameByNumber[t]?.uppercased() == "LAYOUT"):
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: t)
                let layout = DWGTableDecoders.readLayout(
                    merged, r2004Plus: reader.r2004Plus,
                    r2007Plus: reader.r2007Plus,
                    r13_15Only: info.tier == .ac12 || info.tier == .ac15)
                if merged.hasError { report.failedRecords += 1; continue }
                if !layout.name.isEmpty { layouts.append(layout) }
            case let t where t >= 500
                && classNameByNumber[t]?.uppercased() == "PLOTSETTINGS":
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: t)
                var settings = DWGLayoutData()
                DWGTableDecoders.readPlotSettingsPrefix(
                    merged, r2004Plus: reader.r2004Plus,
                    r2007Plus: reader.r2007Plus,
                    r13_15Only: info.tier == .ac12 || info.tier == .ac15,
                    into: &settings)
                if merged.hasError { report.failedRecords += 1; continue }
                plotSettingsObjects.append(settings)
            case DWGObjectType.dimstyle:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let entry = DWGTableDecoders.readDimStyle(
                    merged, r2007Plus: reader.r2007Plus,
                    r2010Plus: reader.r2010Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                dimStyleNameByHandle[handle] = entry.name
                dimStyleEntries.append(entry)
            case DWGObjectType.dictionary:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                let entries = DWGTableDecoders.readDictionary(
                    merged, r2000Plus: reader.r2000Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                dictionariesByHandle[handle] = entries
            case DWGObjectType.xrecord:
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: type)
                // Only the string payload is retained (for MTEXT
                // "ACAD_MTEXT_2008_RT" extension records); other
                // xrecords decode to nil or an unused string.
                if let text = DWGTableDecoders.readXrecordText(
                    merged, r2007Plus: reader.r2007Plus), !text.isEmpty {
                    xrecordTextByHandle[handle] = text
                } else if merged.hasError {
                    report.failedRecords += 1
                    continue
                }
            case 20, 21, 22, 23, 24, 25, 26:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let data = DWGEntityDecoders.readDimension(merged, typeCode: type)
                if merged.hasError { report.failedRecords += 1; continue }
                dimensions.append((common, type, data))
            case DWGObjectType.leader:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let data = DWGEntityDecoders.readLeader(
                    merged, r13_14Only: info.tier == .ac12,
                    r2010Plus: reader.r2010Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                leaders.append((common, data))
            case DWGObjectType.polyline2D:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let header = DWGEntityDecoders.readPolyline2DHeader(
                    merged, r2004Plus: reader.r2004Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                polylines2D.append((common, header.flags, header.elevation, header.startWidth, header.endWidth, header.normal))
            case DWGObjectType.vertex2D:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let vertex = DWGEntityDecoders.readVertex2D(merged, r2010Plus: reader.r2010Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                // Raw OCS coordinates; the owning polyline header's
                // extrusion is applied at assembly time.
                vertices2DByOwner[common.ownerHandle, default: []].append(vertex)
            case DWGObjectType.polyline3D:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let closedFlag = DWGEntityDecoders.readPolyline3DHeader(
                    merged, r2004Plus: reader.r2004Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                polylines3D.append((common, closedFlag))
            case DWGObjectType.vertex3D:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let pos = DWGEntityDecoders.readVertex3D(merged)
                if merged.hasError { report.failedRecords += 1; continue }
                vertices3DByOwner[common.ownerHandle, default: []].append(yflip(pos))
            case DWGObjectType.insert, DWGObjectType.minsert:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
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
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let attrib = DWGEntityDecoders.readAttrib(
                    merged, r13_14Only: info.tier == .ac12,
                    r2007Plus: reader.r2007Plus, r2010Plus: reader.r2010Plus,
                    r2018Plus: info.versionString == "AC1032")
                if merged.hasError { report.failedRecords += 1; continue }
                attribsByOwner[common.ownerHandle, default: []].append(attrib)
            case DWGObjectType.attdef:
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: type),
                    mapHandle: handle, report: &report)
                let attdef = DWGEntityDecoders.readAttDef(
                    merged, r13_14Only: info.tier == .ac12,
                    r2007Plus: reader.r2007Plus, r2010Plus: reader.r2010Plus,
                    r2018Plus: info.versionString == "AC1032")
                if merged.hasError { report.failedRecords += 1; continue }
                attdefsByOwner[common.ownerHandle, default: []].append((common, attdef))
                attdefByHandle[handle] = attdef
            case let t where t >= 500
                && classNameByNumber[t]?.uppercased() == "MULTILEADER":
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: t),
                    mapHandle: handle, report: &report)
                let data = DWGEntityDecoders.readMultiLeader(merged)
                if merged.hasError { report.failedRecords += 1; continue }
                multiLeaders.append((common, data))
            case let t where t >= 500
                && classNameByNumber[t]?.uppercased() == "ACAD_TABLE":
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: t),
                    mapHandle: handle, report: &report)
                let data = DWGEntityDecoders.readTable(
                    merged,
                    r13_14Only: info.tier == .ac12,
                    r2004Plus: reader.r2004Plus,
                    r2007Plus: reader.r2007Plus,
                    r2010Plus: reader.r2010Plus,
                    r2013Plus: reader.r2013Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                acadTables.append((common, data))
            case let t where t >= 500
                && classNameByNumber[t]?.uppercased() == "TABLESTYLE":
                let common = reader.readCommonNonEntityData(reader: merged, typeCode: t)
                let style = DWGTableDecoders.readTableStyle(
                    merged, r2007Plus: reader.r2007Plus, r2010Plus: reader.r2010Plus)
                if merged.hasError { report.failedRecords += 1; continue }
                tableStylesByHandle[handle] = (common, style)
            case let t where t >= 500
                && classNameByNumber[t]?.uppercased() == "CELLSTYLEMAP":
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: t)
                let styles = DWGTableDecoders.readCellStyleMap(merged)
                if merged.hasError { report.failedRecords += 1; continue }
                cellStyleMapsByHandle[handle] = styles
            case let t where supportedEntities.contains(t):
                let common = normalized(
                    reader.readCommonEntityData(reader: merged, typeCode: t),
                    mapHandle: handle, report: &report)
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
                lineType: ltypeNameByHandle[data.linetypeHandle] ?? "CONTINUOUS",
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
        // Paper entities grouped by owning paper-space block header so
        // each LAYOUT becomes its own sheet view.
        var paperByBlock: [UInt64: [CADEntity]] = [:]
        let defaultPaperHandle = blockControl?.paperSpace
            ?? paperHandles.min() ?? 0
        var blockPrims: [UInt64: [CADPrimitive]] = [:]
        var blockPrimStyles: [UInt64: [Int: CADPrimitiveStyle]] = [:]
        var blockPrimXData: [UInt64: [Int: [String: XDataValue]]] = [:]
        var blockUUIDByHandle: [UInt64: UUID] = [:]
        for header in blockHeaders { blockUUIDByHandle[header.handle] = UUID() }

        func place(
            _ prims: [CADPrimitive],
            common: DWGEntityCommon,
            polylineWidth: Double? = nil,
            textXData: [String: XDataValue] = [:],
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
                // Standalone text entities follow the DXF import model
                // (DXFImporter.normalizedStandaloneTextGeometry):
                // geometry at the origin, placement in the entity
                // transform. The dxf.text renderer path positions
                // entities from the transform alone.
                var entityColored = colored
                var entityTransform: Transform3D?
                if !textXData.isEmpty, colored.count == 1,
                   case .text(let position, let value, let h, let rot,
                              let style, let ah, let av, let w, let col) = colored[0] {
                    entityColored = [.text(
                        position: .zero, text: value, height: h, rotation: 0,
                        style: style, alignH: ah, alignV: av,
                        mtextWidth: w, color: col)]
                    var t = Transform3D.translated(by: position)
                    if abs(rot) > 1e-12 {
                        t = t.multiplying(by: .rotated(by: rot))
                    }
                    entityTransform = t
                }
                var entity = makeEntity(layerID, entityColored)
                if let entityTransform { entity.transform = entityTransform }
                // Mirror DXFImporter's dxf.handle stamp so every
                // native-produced entity is traceable to its DWG/DXF
                // handle (Properties panel, handle-based lookups).
                if common.common.handle != 0 {
                    entity.xdata["dxf.handle"] = .string(
                        String(common.common.handle, radix: 16).uppercased())
                }
                if common.lineWeight < 24 {
                    entity.xdata["dxf.lineWeight"] = .double(lineWeightMM(index: common.lineWeight))
                }
                // Mirror DXFImporter.entityStyleXData linetype keys
                // (entity factor x global $LTSCALE). DWG
                // linetypeFlags: 0=ByLayer, 1=ByBlock, 2=Continuous,
                // 3=explicit handle.
                entity.xdata["dxf.lineType"] = .string(
                    Self.linetypeName(common: common, nameByHandle: ltypeNameByHandle))
                entity.xdata["dxf.lineTypeScale"] = .double(
                    (common.linetypeScale > 0 ? common.linetypeScale : 1.0)
                        * globalLTScale)
                if let pw = polylineWidth, pw > 1e-12 {
                    entity.xdata["dxf.polylineWidth"] = .double(pw)
                }
                if !textXData.isEmpty {
                    entity.xdata.merge(textXData) { _, new in new }
                }
                if isPaper {
                    entity.drawOrder = paperEntities.count
                    paperEntities.append(entity)
                    let key = mode == 0 && paperHandles.contains(owner)
                        ? owner : defaultPaperHandle
                    paperByBlock[key, default: []].append(entity)
                } else {
                    entity.drawOrder = modelEntities.count
                    modelEntities.append(entity)
                }
            } else {
                let startIndex = blockPrims[owner, default: []].count
                blockPrims[owner, default: []].append(contentsOf: colored)
                // Per-primitive source handle, like DXF block prims.
                var primXData = textXData
                if common.common.handle != 0 {
                    primXData["dxf.handle"] = .string(
                        String(common.common.handle, radix: 16).uppercased())
                }
                if !primXData.isEmpty {
                    for offset in 0..<colored.count {
                        blockPrimXData[owner, default: [:]][startIndex + offset] = primXData
                    }
                }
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
                        var xd = blockPrimXData[owner]?[startIndex + offset] ?? [:]
                        xd["dxf.dimensionDefpoint"] = .int(1)
                        blockPrimXData[owner, default: [:]][startIndex + offset] = xd
                    }
                }
            }
        }

        // MTEXT contents with 2008 paragraph formatting (`\p` codes)
        // live in an "ACAD_MTEXT_2008_RT" XRECORD in the entity's
        // extension dictionary; the legacy MTEXT text field omits
        // those codes. Prefer the XRECORD string so paragraph
        // alignment survives (matching ODA/AutoCAD DXF export).
        func mtext2008Value(xdictionaryHandle: UInt64?) -> String? {
            guard let dictHandle = xdictionaryHandle,
                  let entries = dictionariesByHandle[dictHandle],
                  let entry = entries.first(where: {
                      $0.name.caseInsensitiveCompare("ACAD_MTEXT_2008_RT") == .orderedSame
                  }),
                  let text = xrecordTextByHandle[entry.handle], !text.isEmpty
            else { return nil }
            return text
        }
        for index in decoded.indices {
            if case .mtext(var mtext) = decoded[index].body,
               let value2008 = mtext2008Value(
                xdictionaryHandle: decoded[index].common.xdictionaryHandle) {
                mtext.value = value2008
                decoded[index].body = .mtext(mtext)
            }
        }
        for index in multiLeaders.indices {
            if let value2008 = mtext2008Value(
                xdictionaryHandle: multiLeaders[index].common.xdictionaryHandle) {
                multiLeaders[index].data.text = value2008
            }
        }

        // Leader annotations are fused into the leader entity (mirrors the
        // DXF importer's attachedLeaderAnnotations suppression).
        let leaderAnnotationHandles = Set(leaders.map(\.data.annotationHandle)).subtracting([0])
        // Block-content leaders (annotation type 2) annotate an INSERT,
        // which is fused the same way instead of placed standalone.
        let leaderBlockAnnotationHandles = Set(
            leaders.filter { $0.data.annotationType == 2 }.map(\.data.annotationHandle)
        ).subtracting([0])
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
            let prims = primsForBody(
                entity.body, styleNameByHandle: styleNameByHandle,
                textStyles: textStyles)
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
                textXData: entity.body.textXData(styleNameByHandle: styleNameByHandle),
                isDimensionDefpoint: isDimDefpoint
            ) { layerID, colored in
                CADEntity(layerID: layerID, localGeometry: colored)
            }
        }

        for polyline in polylines2D {
            let handle = polyline.common.common.handle
            let rawVertices = vertices2DByOwner[handle] ?? []
            guard !rawVertices.isEmpty else { continue }
            let polylineMirrored = isMirroredOCS(polyline.normal)
            var vertices = rawVertices.map { v in
                CADPolylineVertex(
                    position: cadOCSPoint(v.position, normal: polyline.normal),
                    bulge: polylineMirrored ? v.bulge : -v.bulge,
                    startWidth: v.startWidth, endWidth: v.endWidth)
            }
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

        // Merge any referenced CELLSTYLEMAP entries into TABLESTYLE records
        // before converting ACAD_TABLE entities so named styles and margins
        // are available even when stored only in the extension dictionary.
        for (handle, var entry) in tableStylesByHandle {
            var mapHandles: [UInt64] = []
            if entry.data.cellStyleMapHandle != 0 {
                mapHandles.append(entry.data.cellStyleMapHandle)
            }
            if let dictHandle = entry.common.xdictionaryHandle,
               let dictEntries = dictionariesByHandle[dictHandle],
               let mapEntry = dictEntries.first(where: {
                   $0.name.caseInsensitiveCompare("ACAD_ROUNDTRIP_2008_TABLESTYLE_CELLSTYLEMAP") == .orderedSame
               }),
               mapEntry.handle != 0,
               !mapHandles.contains(mapEntry.handle) {
                mapHandles.append(mapEntry.handle)
            }
            var changed = false
            for mapHandle in mapHandles {
                guard let styles = cellStyleMapsByHandle[mapHandle] else { continue }
                for named in styles {
                    if named.id != 0, entry.data.namedCellStylesByID[named.id] == nil {
                        entry.data.namedCellStylesByID[named.id] = named
                        changed = true
                    }
                    guard let cs = named.cellStyle else { continue }
                    switch named.name.uppercased() {
                    case "_TITLE":
                        if entry.data.titleRowStyle.alignment == nil {
                            DWGTableStreamHelpers.applyCellStyle(cs, to: &entry.data.titleRowStyle)
                            changed = true
                        }
                    case "_HEADER":
                        if entry.data.headerRowStyle.alignment == nil {
                            DWGTableStreamHelpers.applyCellStyle(cs, to: &entry.data.headerRowStyle)
                            changed = true
                        }
                    case "_DATA":
                        if entry.data.horizontalMargin == nil && cs.hasMargins {
                            entry.data.horizontalMargin = cs.horizontalMargin
                            changed = true
                        }
                        if entry.data.verticalMargin == nil && cs.hasMargins {
                            entry.data.verticalMargin = cs.verticalMargin
                            changed = true
                        }
                        if entry.data.dataRowStyle.alignment == nil {
                            DWGTableStreamHelpers.applyCellStyle(cs, to: &entry.data.dataRowStyle)
                            changed = true
                        }
                    default:
                        break
                    }
                }
            }
            if changed {
                tableStylesByHandle[handle] = entry
            }
        }

        for table in acadTables {
            let tableStyle = tableStylesByHandle[table.data.styleHandle]?.data
            let displayBlockPrims = table.data.insert.blockHandle != 0
                ? (blockPrims[table.data.insert.blockHandle] ?? [])
                : []
            guard let tableData = Self.buildDataTableData(
                from: table.data,
                tableStyle: tableStyle,
                styleNameByHandle: styleNameByHandle,
                blockNameByHandle: Dictionary(
                    uniqueKeysWithValues: blockHeaders.map {
                        ($0.handle, $0.data.name)
                    }),
                attdefTagByHandle: Dictionary(
                    uniqueKeysWithValues: attdefByHandle.map {
                        ($0.key, $0.value.tag)
                    }),
                displayBlockPrims: displayBlockPrims
            ) else {
                if table.data.insert.blockHandle != 0 {
                    inserts.append((table.common, table.data.insert))
                }
                continue
            }
            place(
                [.table(data: tableData, origin: yflip(table.data.insert.insertPoint))],
                common: table.common
            ) { layerID, colored in
                CADEntity(layerID: layerID, localGeometry: colored)
            }
            report.decodedEntities += 1
        }

        var blocks: [CADBlock] = []
        var pendingXrefs: [DXFPendingXref] = []
        var blockBaseByHandle: [UInt64: Vector3] = [:]
        for header in blockHeaders {
            let upper = header.data.name.uppercased()
            if upper.hasPrefix("*MODEL_SPACE") || upper.hasPrefix("*PAPER_SPACE") { continue }
            let name = header.data.name.isEmpty ? "Block_\(header.handle)" : header.data.name
            // External reference: descriptor only — geometry comes
            // from the referenced file via the XrefLoader (same
            // contract as DXFImporter).
            if header.data.isXref {
                let descriptor = CADXrefDescriptor(
                    savedPath: header.data.xrefPath,
                    isOverlay: header.data.isXrefOverlay)
                let uuid = blockUUIDByHandle[header.handle] ?? UUID()
                var flags = CADXrefDescriptor.Flags.xref
                if descriptor.isOverlay {
                    flags |= CADXrefDescriptor.Flags.xrefOverlay
                }
                if header.data.anonymous {
                    flags |= CADXrefDescriptor.Flags.anonymous
                }
                blocks.append(CADBlock(
                    handle: uuid, name: name, geometry: [],
                    dxfFlags: flags, xrefDescriptor: descriptor))
                pendingXrefs.append(DXFPendingXref(
                    blockHandle: uuid, blockName: name,
                    savedPath: descriptor.savedPath,
                    isOverlay: descriptor.isOverlay))
                continue
            }
            let base = yflip(header.data.basePoint)
            blockBaseByHandle[header.handle] = base
            let geometry = (blockPrims[header.handle] ?? []).map { translatePrim($0, byNegating: base) }
            let definitions = (attdefsByOwner[header.handle] ?? []).map { entry in
                let p = yflip(entry.data.text.insertionPoint)
                return CADAttributeDefinition(
                    tag: entry.data.tag,
                    prompt: entry.data.prompt,
                    defaultValue: entry.data.text.value
                        .replacingOccurrences(of: "\\P", with: "\n"),
                    position: Vector3(x: p.x - base.x, y: p.y - base.y, z: p.z - base.z),
                    height: entry.data.text.height,
                    rotation: -entry.data.text.rotation,
                    style: styleNameByHandle[entry.data.text.styleHandle],
                    alignH: Int(entry.data.text.horizontalAlignment),
                    alignV: Int(entry.data.text.verticalAlignment),
                    flags: Int(entry.data.flags),
                    layerName: layerDataByHandle[entry.common.layerHandle]?.name)
            }
            blocks.append(CADBlock(
                handle: blockUUIDByHandle[header.handle] ?? UUID(),
                name: name,
                geometry: geometry,
                primitiveStyles: blockPrimStyles[header.handle] ?? [:],
                primitiveXData: blockPrimXData[header.handle] ?? [:],
                attributeDefinitions: definitions))
        }

        for insert in inserts {
            if leaderBlockAnnotationHandles.contains(insert.common.common.handle) { continue }
            guard let blockID = blockUUIDByHandle[insert.data.blockHandle],
                  let block = blocks.first(where: { $0.handle == blockID }) else { continue }
            let values: [String: CADAttributeValue] = Dictionary(
                (attribsByOwner[insert.common.common.handle] ?? []).map {
                    ($0.tag.uppercased(), CADAttributeValue(
                        value: $0.text.value.replacingOccurrences(of: "\\P", with: "\n")))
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
            // Block annotation (type 2): resolve the fused INSERT.
            var blockAnnotation: (name: String, position: Vector3, scale: Double,
                                  rotation: Double,
                                  attributes: [CADLeaderBlockAttribute])?
            if data.annotationType == 2,
               let ins = inserts.first(where: {
                   $0.common.common.handle == data.annotationHandle
               }),
               let bID = blockUUIDByHandle[ins.data.blockHandle],
               let blk = blocks.first(where: { $0.handle == bID }) {
                let attrs = (attribsByOwner[data.annotationHandle] ?? [])
                    .enumerated().map { i, a in
                        CADLeaderBlockAttribute(
                            tag: a.tag,
                            text: a.text.value.replacingOccurrences(of: "\\P", with: "\n"),
                            position: yflip(a.text.insertionPoint),
                            height: a.text.height,
                            rotation: -a.text.rotation,
                            styleName: styleNameByHandle[a.text.styleHandle] ?? "Standard",
                            alignH: Int(a.text.horizontalAlignment),
                            alignV: Int(a.text.verticalAlignment),
                            index: i)
                    }
                blockAnnotation = (
                    blk.name, yflip(ins.data.insertPoint), ins.data.xScale,
                    -ins.data.rotation, attrs)
            }
            let vertices = data.vertices.map(yflip)
            let arrowSize = data.dimasz > 1e-9
                ? data.dimasz
                : (data.textHeight > 1e-9 ? data.textHeight : 0.18)
            let contentPosition = blockAnnotation?.position
                ?? annotation?.position ?? vertices.last ?? .zero
            // Hook line (DXF 74/75), mirroring
            // DXFImporter.legacyLeaderHookDirection: only a leader with
            // a hookline (derived in readLeader, as AutoCAD/ODA do)
            // gets a landing segment beyond its last vertex, of length
            // text width + DIMGAP. Without this, CADLeaderStyle's
            // defaults (landing/dogleg on, length 8.0) fabricate an
            // 8-unit line at every leader tip. The DWG builder does not
            // decode DIMSTYLE variables yet, so the DIMGAP term is
            // omitted instead of guessed (it is also zero-width for
            // R2010+, which stores neither text width nor gap).
            let hookDirection: Vector3? = {
                guard data.hooklineOn, vertices.count >= 2,
                      let last = vertices.last else { return nil }
                let previous = vertices[vertices.count - 2]
                let segmentDirection = (last - previous).normalized
                if segmentDirection.magnitudeSquared > 1e-18 {
                    return segmentDirection
                }
                var horizontal = yflip(data.horizontalDirection).normalized
                if horizontal.magnitudeSquared <= 1e-18 {
                    horizontal = Vector3(
                        x: contentPosition.x >= last.x ? 1 : -1, y: 0, z: 0)
                } else if !data.hooklineOnXDir {
                    horizontal = horizontal * -1
                }
                return horizontal
            }()
            let hookLength = hookDirection == nil
                ? 0
                : max(data.textWidth, 0)
            var style = CADLeaderStyle(
                name: dimStyleNameByHandle[data.dimstyleHandle] ?? "Standard",
                pathType: data.pathType == 1 ? .spline : .straight,
                arrowEnabled: data.arrowheadOn,
                arrowSize: arrowSize,
                landingEnabled: hookLength > 1e-9,
                doglegEnabled: hookLength > 1e-9,
                doglegLength: hookLength,
                contentGap: 0,
                textHeight: data.textHeight > 0 ? data.textHeight : 2.5)
            if let blockAnnotation { style.blockScale = blockAnnotation.scale }
            let leaderData = CADLeaderData(
                styleName: style.name,
                branches: [CADLeaderBranch(
                    vertices: vertices,
                    doglegDirection: hookDirection,
                    doglegLength: hookLength > 1e-9 ? hookLength : nil)],
                contentType: blockAnnotation != nil
                    ? .block : (annotation != nil ? .mtext : .none),
                text: annotation?.value ?? "",
                blockName: blockAnnotation?.name,
                contentPosition: contentPosition,
                contentRotation: blockAnnotation?.rotation ?? 0,
                textWidth: data.textWidth > 0 ? data.textWidth : nil,
                blockAttributes: blockAnnotation.flatMap {
                    $0.attributes.isEmpty ? nil : $0.attributes
                },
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

        for ml in multiLeaders {
            let d = ml.data
            let branches = d.roots.flatMap { root in
                root.lines.map { line in
                    CADLeaderBranch(
                        vertices: line.points.map(yflip),
                        doglegDirection: yflip(root.direction),
                        doglegLength: root.landingDistance,
                        leaderLineIndex: Int(line.index))
                }
            }
            guard !branches.isEmpty else { continue }
            let blockHandle = d.contextBlockHandle != 0
                ? d.contextBlockHandle : d.blockContentHandle
            let resolvedBlock = blockHandle == 0 ? nil
                : blockUUIDByHandle[blockHandle].flatMap { id in
                    blocks.first { $0.handle == id }
                }
            let contentType: CADLeaderContentType
            if d.hasBlock || (d.contentType == 1 && resolvedBlock != nil) {
                contentType = .block
            } else if d.hasText {
                contentType = .mtext
            } else {
                contentType = .none
            }
            let pathType: CADLeaderPathType
            switch d.pathType {
            case 0: pathType = .none
            case 2: pathType = .spline
            default: pathType = .straight
            }
            var style = CADLeaderStyle(
                name: "Standard",
                pathType: pathType,
                arrowEnabled: d.arrowheadSize > 0 || d.contextArrowheadSize > 0,
                arrowSize: d.contextArrowheadSize > 0
                    ? d.contextArrowheadSize : d.arrowheadSize,
                landingEnabled: d.enableLanding,
                doglegEnabled: d.enableDogleg,
                doglegLength: d.doglegLength,
                contentGap: d.landingGap,
                textHeight: d.contextTextHeight > 0 ? d.contextTextHeight : 2.5,
                textStyleName: styleNameByHandle[d.contextTextStyleHandle]
                    ?? styleNameByHandle[d.textStyleHandle] ?? "Standard",
                textFrameEnabled: d.textFrame,
                blockScale: d.hasBlock ? d.contextBlockScale.x : d.blockScale.x,
                blockRotation: -d.blockRotation)
            style.textAlignment = CADLeaderTextAlignment(rawValue: Int(d.textAlignment))
            style.textAngleType = CADLeaderTextAngleType(rawValue: Int(d.textAngleType))
            style.textAttachmentDirection = CADLeaderTextAttachmentDirection(
                rawValue: Int(d.textAttachmentDirection))
            style.leftAttachment = CADLeaderTextAttachment(rawValue: Int(d.leftAttachment))
            style.rightAttachment = CADLeaderTextAttachment(rawValue: Int(d.rightAttachment))
            style.topAttachment = CADLeaderTextAttachment(rawValue: Int(d.topAttachment))
            style.bottomAttachment = CADLeaderTextAttachment(rawValue: Int(d.bottomAttachment))
            style.extendLeaderToText = d.extendLeaderToText
            let blockAttributes: [CADLeaderBlockAttribute]? = {
                guard contentType == .block, let block = resolvedBlock,
                      !d.blockAttributes.isEmpty else { return nil }
                let values = d.blockAttributes.compactMap { ba -> CADLeaderBlockAttribute? in
                    guard let attdef = attdefByHandle[ba.definitionHandle],
                          let def = block.attributeDefinitions.first(where: {
                              $0.key == attdef.tag.uppercased()
                          }) else { return nil }
                    return CADLeaderBlockAttribute(
                        definitionHandle: UInt32(clamping: ba.definitionHandle),
                        tag: attdef.tag,
                        text: ba.text.replacingOccurrences(of: "\\P", with: "\n"),
                        position: def.position,
                        height: def.height > 0 ? def.height : style.textHeight,
                        rotation: def.rotation,
                        styleName: def.style ?? "Standard",
                        alignH: def.alignH, alignV: def.alignV,
                        index: Int(ba.index), width: ba.width)
                }
                return values.isEmpty ? nil : values
            }()
            let contentPosition = d.hasText
                ? yflip(d.textLocation)
                : (d.hasBlock ? yflip(d.blockLocation) : yflip(d.contentBasePoint))
            let leaderData = CADLeaderData(
                styleName: style.name,
                branches: branches,
                contentType: contentType,
                text: DXFEntityConverter.cleanMTextFormatting(d.text),
                sourceText: d.text,
                blockName: contentType == .block ? resolvedBlock?.name : nil,
                contentPosition: contentPosition,
                contentBasePosition: yflip(d.contentBasePoint),
                contentRotation: contentType == .block
                    ? -d.contextBlockRotation + d.blockRotation
                    : -d.textRotation,
                textWidth: d.textWidth > 0 ? d.textWidth : nil,
                textDirection: yflip(d.textDirection),
                textDirectionNegative: d.textDirectionNegative,
                textAttachmentPoint: Int(d.textAttachmentPoint),
                textAttachment: CADLeaderTextAttachment(
                    rawValue: Int(d.contextLeftAttachment)),
                textFlowDirection: Int(d.textFlowDirection),
                blockAttributes: blockAttributes,
                isLegacyLeader: false,
                styleOverrides: style)
            let geometry = CADLeaderGeometry.build(
                data: leaderData, style: style,
                blockResolver: { name in
                    blocks.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                })
            let mode = ml.common.entityMode
            let owner = ml.common.ownerHandle
            let isBlockOwned = mode == 0
                && owner != modelHandle
                && !paperHandles.contains(owner)
                && blockHeaderHandles.contains(owner)
            if isBlockOwned,
               let ownerUUID = blockUUIDByHandle[owner],
               let ownerIndex = blocks.firstIndex(where: { $0.handle == ownerUUID }) {
                let ownerBase = blockBaseByHandle[owner] ?? .zero
                let layerID = layerUUIDByHandle[ml.common.layerHandle] ?? layer0.handle
                let layerColor = layers.first(where: { $0.handle == layerID })?.color
                let shifted = geometry.map { prim in
                    let recolored = recolor(prim, entityColor: ml.common.color, layerColor: layerColor)
                    return translatePrim(recolored, byNegating: ownerBase)
                }
                blocks[ownerIndex].geometry.append(contentsOf: shifted)
                blocks[ownerIndex].updateBoundingBox()
                report.decodedEntities += 1
                continue
            }
            place(geometry, common: ml.common) { layerID, colored in
                CADEntity(
                    layerID: layerID, localGeometry: colored,
                    leaderData: CADLeaderDataBox(leaderData))
            }
            report.decodedEntities += 1
        }

        // MARK: Views (Model + one sheet per LAYOUT)
        //
        // Mirrors DXFImporter.convertDXFToCAD sheet assembly: paper
        // entities plus model entities projected through floating
        // viewports, synthetic fit-projection for sheets with no
        // drafted paper content, effective plot settings with the
        // unconfigured-sheet fallback chain, white background, and
        // stored viewport definitions (OFF viewports included).
        let orderedLayouts = layouts.sorted { lhs, rhs in
            if lhs.tabOrder != rhs.tabOrder { return lhs.tabOrder < rhs.tabOrder }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let layoutEntries = orderedLayouts.map { Self.layoutEntry(from: $0) }
        let modelLayoutIndex = orderedLayouts.firstIndex {
            $0.name.caseInsensitiveCompare("Model") == .orderedSame
        }
        let modelPlotSettings = modelLayoutIndex.map {
            CADPlotSettings(layout: layoutEntries[$0])
        }
        var views: [DXFDrawingView] = [DXFDrawingView(
            name: modelLayoutIndex.map { orderedLayouts[$0].name } ?? "Model",
            kind: .model,
            entities: modelEntities,
            layoutSettings: modelPlotSettings?.layoutSettings,
            plotSettings: modelPlotSettings)]

        // Named page setups (standalone PLOTSETTINGS objects).
        let namedPageSetups: [CADNamedPageSetup] = plotSettingsObjects.compactMap { data in
            let name = data.pageSetupName
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return CADNamedPageSetup(
                name: name,
                settings: CADPlotSettings(layout: Self.layoutEntry(from: data)),
                isModelType: (data.plotFlags & 1024) != 0)
        }

        let fallbackSettings: CADPlotSettings? = {
            if let idx = orderedLayouts.firstIndex(where: {
                $0.name.caseInsensitiveCompare("Model") != .orderedSame
                    && $0.paperWidth > 0 && $0.paperHeight > 0
                    && ($0.plotPaperUnits == 0 || $0.plotPaperUnits == 1)
            }) {
                return CADPlotSettings(layout: layoutEntries[idx])
            }
            if let modelPlotSettings, modelPlotSettings.paperWidthMM > 0,
               modelPlotSettings.paperHeightMM > 0 {
                return modelPlotSettings
            }
            if let named = namedPageSetups.first(where: {
                $0.settings.paperWidthMM > 0 && $0.settings.paperHeightMM > 0
            }) {
                return named.settings
            }
            if let idx = orderedLayouts.firstIndex(where: {
                $0.name.caseInsensitiveCompare("Model") != .orderedSame
                    && $0.paperWidth > 0 && $0.paperHeight > 0
            }) {
                return CADPlotSettings(layout: layoutEntries[idx])
            }
            return nil
        }()

        // Layer lookups for per-viewport frozen-layer overrides.
        let layerIDByUpperName: [String: UUID] = Dictionary(
            layers.map { ($0.name.uppercased(), $0.handle) },
            uniquingKeysWith: { first, _ in first })
        let layerNameByDWGHandle32: [UInt32: String] = Dictionary(
            layerDataByHandle.map { (UInt32(clamping: $0.key), $0.value.name) },
            uniquingKeysWith: { first, _ in first })

        var claimedPaperBlocks = Set<UInt64>()
        var sheetNameTaken = Set(views.map { $0.name.uppercased() })
        for (index, layout) in orderedLayouts.enumerated()
        where layout.name.caseInsensitiveCompare("Model") != .orderedSame {
            let entry = layoutEntries[index]
            claimedPaperBlocks.insert(layout.blockRecordHandle)
            sheetNameTaken.insert(layout.name.uppercased())
            var paper = paperByBlock[layout.blockRecordHandle] ?? []
            let paperDrawOrderOffset = modelEntities.count + 1
            for i in paper.indices where paper[i].drawOrder != Int.max {
                paper[i].drawOrder += paperDrawOrderOffset
            }

            // Floating viewports owned by this layout's paper block
            // (the layout's own viewport handle list disambiguates
            // mode-1 viewports with no owner handle).
            var viewportSources = sheetViewportEntitiesByBlock[layout.blockRecordHandle] ?? []
            if !layout.viewportHandles.isEmpty {
                // The LAYOUT viewport list is authoritative for
                // both membership and order (mode-1 viewports carry
                // no owner handle to group by).
                let byLayoutList = layout.viewportHandles.compactMap {
                    sheetViewportEntitiesByHandle[$0]
                }
                if !byLayoutList.isEmpty {
                    viewportSources = byLayoutList
                }
            }
            if layout.viewportHandles.isEmpty {
                viewportSources.sort { $0.handle < $1.handle }
            }
            // DWG stores no viewport ID: the first viewport in
            // layout order is the overall (system) viewport, as
            // AutoCAD/ODA number them on DXF export.
            if let system = viewportSources.first {
                system.vpID = 1
                system.vpStatus = 1
            }
            for source in viewportSources {
                if let layerHandle = sheetViewportLayerHandleByHandle[
                    UInt64(source.handle)],
                   let name = layerDataByHandle[layerHandle]?.name {
                    source.layer = name
                }
                // ZEPHYR_VP extended data (display-locked, stable
                // id, override records) mirrors DXFReader's xdata
                // handling; APPID names may be defined after the
                // viewport record, so resolution happens here.
                if let blocks = sheetViewportXDataByHandle[UInt64(source.handle)] {
                    for block in blocks
                    where appNameByHandle[block.appHandle]?
                        .caseInsensitiveCompare("ZEPHYR_VP") == .orderedSame {
                        for text in block.strings {
                            if text.hasPrefix("VPLOCKED:") {
                                source.displayLocked = text.dropFirst("VPLOCKED:".count) == "1"
                            } else if text.hasPrefix("VPSTABLEID:") {
                                source.stableID = String(text.dropFirst("VPSTABLEID:".count))
                            } else if text.hasPrefix("VPOVR:") {
                                source.overrideRecords.append(String(text.dropFirst("VPOVR:".count)))
                            }
                        }
                    }
                }
            }
            let floatingPairs = DXFImporter.normalizedFloatingViewports(
                from: viewportSources.map { $0 as DXFEntity })
            let usableFloating = floatingPairs.map(\.viewport).filter(\.isUsable)
            let viewports = DXFImporter.recenteredLegacyFloatingViewports(
                usableFloating,
                settings: CADPlotSettings(layout: entry),
                modelEntities: modelEntities,
                sheetName: layout.name)
            let storedSheetViewports = floatingPairs.map { pair in
                viewports.first(where: { $0.id == pair.viewport.id }) ?? pair.viewport
            }
            let sheetViewportOverrides: ViewportOverrideMap = {
                var map: ViewportOverrideMap = [:]
                for (source, viewport) in floatingPairs where viewport.isUsable {
                    var deltas: [String: ViewportLayerOverride] = [:]
                    for handle in source.frozenLayerHandles where handle != 0 {
                        guard let name = layerNameByDWGHandle32[handle],
                              let layerID = layerIDByUpperName[name.uppercased()]
                        else { continue }
                        let key = ViewportIdentity.layerKey(layerID)
                        var current = deltas[key] ?? ViewportLayerOverride()
                        current.frozen = true
                        deltas[key] = current
                    }
                    // VPOVR records mirror DXFImporter's merge:
                    // parsed deltas replace, frozen state unions.
                    for record in source.overrideRecords {
                        guard let (name, parsed) = ViewportOverrideRecord.decode(record),
                              let layerID = layerIDByUpperName[
                                name.trimmingCharacters(in: .whitespacesAndNewlines)
                                    .uppercased()]
                        else { continue }
                        let key = ViewportIdentity.layerKey(layerID)
                        var current = deltas[key] ?? ViewportLayerOverride()
                        let wasFrozen = current.frozen
                        current = parsed
                        current.frozen = wasFrozen || parsed.frozen
                        if !current.isEmpty { deltas[key] = current }
                    }
                    if !deltas.isEmpty { map[viewport.stableID] = deltas }
                }
                return map
            }()

            var projectedEntities: [CADEntity] = []
            let xrefBlockIDs = Set(pendingXrefs.map(\.blockHandle))
            for viewport in viewports {
                let projection = viewport.modelToPaperTransform
                for modelEntity in modelEntities {
                    // Xref inserts carry no local geometry until the
                    // XrefLoader resolves them, so they cannot be
                    // bounds-tested — project unconditionally, same
                    // as DXFImporter.
                    let isXrefInsert = modelEntity.blockID.map {
                        xrefBlockIDs.contains($0)
                    } ?? false
                    guard isXrefInsert || viewport.intersects(modelEntity) else {
                        continue
                    }
                    let projectedDrawOrder = modelEntity.drawOrder == Int.max
                        ? Int.max
                        : modelEntity.drawOrder + 1
                    projectedEntities.append(CADEntity(
                        layerID: modelEntity.layerID,
                        blockID: modelEntity.blockID,
                        localGeometry: modelEntity.localGeometry,
                        dimensionMetadata: modelEntity.dimensionMetadata,
                        leaderData: modelEntity.leaderData,
                        arrayData: modelEntity.arrayData,
                        transform: projection.multiplying(by: modelEntity.transform),
                        xdata: viewport.projectedXData(modelEntity.xdata),
                        drawOrder: projectedDrawOrder,
                        localBoundingBox: modelEntity.localBoundingBox,
                        anchorPoints: modelEntity.anchorPoints))
                }
            }

            // Synthetic fit projection only for effectively empty
            // sheets (mirrors DXFImporter: VIEWPORT-only or empty
            // paper still gets the model fit; drafted sheets don't).
            let paperHasDraftedContent = paper.contains {
                ($0.localGeometry?.isEmpty == false)
                    || $0.blockID != nil
                    || $0.dimensionMetadata != nil
                    || $0.leaderData != nil
            }
            let hasConfiguredPaper = layout.paperWidth > 0 && layout.paperHeight > 0
            let effectivePlotSettings: CADPlotSettings
            if hasConfiguredPaper {
                effectivePlotSettings = CADPlotSettings(layout: entry)
            } else if let fallback = fallbackSettings {
                var s = fallback
                s.pageSetupName = layout.pageSetupName.isEmpty
                    ? fallback.pageSetupName : layout.pageSetupName
                s.plotType = 5 // Layout
                s.useStandardScale = true
                s.standardScaleType = 16 // 1:1
                s.standardScaleFactor = 1.0
                s.customScaleNumerator = 1.0
                s.customScaleDenominator = 1.0
                s.plotOriginXMM = 0.0
                s.plotOriginYMM = 0.0
                s.plotFlags &= ~4
                effectivePlotSettings = s
            } else {
                effectivePlotSettings = CADPlotSettings(layout: entry)
            }

            if viewports.isEmpty, !paperHasDraftedContent,
               let projection = DXFImporter.defaultLayoutProjection(
                layout: entry,
                effectivePlotSettings: effectivePlotSettings,
                modelEntities: modelEntities,
                header: {
                    var header = DXFHeaderData()
                    header.extMin = headerVars.extMin
                    header.extMax = headerVars.extMax
                    return header
                }()) {
                let projectionString = DXFImporter.viewportProjectionString(projection)
                for modelEntity in modelEntities {
                    let projectedDrawOrder = modelEntity.drawOrder == Int.max
                        ? Int.max
                        : modelEntity.drawOrder + 1
                    projectedEntities.append(CADEntity(
                        layerID: modelEntity.layerID,
                        blockID: modelEntity.blockID,
                        localGeometry: modelEntity.localGeometry,
                        dimensionMetadata: modelEntity.dimensionMetadata,
                        leaderData: modelEntity.leaderData,
                        arrayData: modelEntity.arrayData,
                        transform: projection.multiplying(by: modelEntity.transform),
                        xdata: DXFImporter.syntheticViewportXData(
                            modelEntity.xdata, projectionString: projectionString),
                        drawOrder: projectedDrawOrder,
                        localBoundingBox: modelEntity.localBoundingBox,
                        anchorPoints: modelEntity.anchorPoints))
                }
            }

            views.append(DXFDrawingView(
                name: layout.name,
                kind: .sheet,
                entities: projectedEntities + paper,
                backgroundColor: .white,
                layoutSettings: effectivePlotSettings.layoutSettings,
                plotSettings: effectivePlotSettings,
                viewportOverrides: sheetViewportOverrides,
                storedViewportDefinitions: storedSheetViewports))
        }

        // Paper entities whose block has no layout object (or files
        // with no LAYOUT objects at all) keep a fallback sheet
        // instead of vanishing.
        var orphanPaper: [CADEntity] = []
        for (key, entities) in paperByBlock where !claimedPaperBlocks.contains(key) {
            orphanPaper.append(contentsOf: entities)
        }
        if !orphanPaper.isEmpty {
            var orphanName = "Layout1"
            var suffix = 1
            while sheetNameTaken.contains(orphanName.uppercased()) {
                suffix += 1
                orphanName = "Layout\(suffix)"
            }
            views.append(DXFDrawingView(
                name: orphanName, kind: .sheet, entities: orphanPaper,
                backgroundColor: .white))
        }

        if textStyles.isEmpty { textStyles = ["Standard": .standard] }
        let result = DXFImportResult(
            layers: layers, blocks: blocks, entities: modelEntities,
            textStyles: textStyles, linetypePatterns: linetypePatterns,
            dimensionStyles: DXFImporter.convertDimensionStyles(
                dimStyleEntries,
                blockNameByHandle: Dictionary(
                    blockHeaders.map {
                        (UInt32(clamping: $0.handle), $0.data.name)
                    }, uniquingKeysWith: { first, _ in first }),
                textStyleNameByHandle: Dictionary(
                    styleNameByHandle.map {
                        (UInt32(clamping: $0.key), $0.value)
                    }, uniquingKeysWith: { first, _ in first })),
            views: views,
            insBase: Vector3(
                x: headerVars.insBase.x, y: -headerVars.insBase.y,
                z: headerVars.insBase.z),
            insUnits: Int(headerVars.insertionUnits),
            pendingXrefs: pendingXrefs,
            paperSpaceLinetypeScale: headerVars.psltscale ? 1 : 0,
            pstyleMode: headerVars.pstyleMode,
            namedPageSetups: namedPageSetups,
            modelSavedView: activeVPort.flatMap(savedModelView(from:)))
        return (result, report)
    }

    /// Entity linetype name from DWG common data, using the same
    /// strings DXF group 6 carries (DXFReader defaults absent to
    /// BYLAYER; DWG flags 0/1/2 are ByLayer/ByBlock/Continuous).
    static func linetypeName(
        common: DWGEntityCommon, nameByHandle: [UInt64: String]
    ) -> String {
        switch common.linetypeFlags {
        case 1: return "BYBLOCK"
        case 2: return "Continuous"
        case 3: return nameByHandle[common.linetypeHandle] ?? "BYLAYER"
        default: return "BYLAYER"
        }
    }

    /// Map a decoded DWG LAYOUT onto the DXF-side layout entry so
    /// CADPlotSettings(layout:) and the sheet fallback chain behave
    /// identically on both import paths. Plot flags mask bit 1024
    /// exactly like DXFReader.parseLayout.
    static func layoutEntry(from layout: DWGLayoutData) -> DXFLayoutEntry {
        DXFLayoutEntry(
            name: layout.name,
            tabOrder: Int(layout.tabOrder),
            blockRecordHandle: UInt32(clamping: layout.blockRecordHandle),
            minimumLimits: layout.minimumLimits,
            maximumLimits: layout.maximumLimits,
            paperName: layout.canonicalMediaName.isEmpty
                ? nil : layout.canonicalMediaName,
            paperWidthMM: layout.paperWidth,
            paperHeightMM: layout.paperHeight,
            marginLM: layout.marginL,
            marginBM: layout.marginB,
            marginRM: layout.marginR,
            marginTM: layout.marginT,
            plotPaperUnits: Int(layout.plotPaperUnits),
            plotRotation: Int(layout.plotRotation),
            pageSetupName: layout.pageSetupName,
            plotConfigName: layout.plotConfigName,
            canonicalMediaName: layout.canonicalMediaName,
            plotViewName: layout.plotViewName,
            styleSheet: layout.styleSheet,
            plotOriginXMM: layout.plotOriginX,
            plotOriginYMM: layout.plotOriginY,
            plotWindowMinX: layout.windowMinX,
            plotWindowMinY: layout.windowMinY,
            plotWindowMaxX: layout.windowMaxX,
            plotWindowMaxY: layout.windowMaxY,
            customScaleNumerator: layout.customScaleNumerator,
            customScaleDenominator: layout.customScaleDenominator,
            plotFlags: Int(layout.plotFlags) & ~1024,
            plotType: Int(layout.plotType),
            standardScaleType: Int(layout.standardScaleType),
            shadePlotMode: Int(layout.shadePlotMode),
            shadePlotResolution: Int(layout.shadePlotResolution),
            shadePlotCustomDPI: Int(layout.shadePlotCustomDPI),
            standardScaleFactor: layout.standardScaleFactor,
            paperImageOriginX: layout.paperImageOriginX,
            paperImageOriginY: layout.paperImageOriginY,
            layoutFlags: Int(layout.layoutFlags))
    }

    /// Saved model view from a VPORT entry, with the same sanity
    /// gates as DXFImporter (normalized top-down direction, no
    /// twist, finite center/height), center only, Y-flipped.
    static func savedModelView(from vport: DWGVPortData) -> SavedModelView? {
        let dir = vport.viewDirection
        let dirLen = (dir.x * dir.x + dir.y * dir.y + dir.z * dir.z).squareRoot()
        guard dirLen.isFinite, dirLen > 1e-12,
              abs(dir.x / dirLen) < 1e-9,
              abs(dir.y / dirLen) < 1e-9,
              dir.z / dirLen > 1 - 1e-9,
              abs(vport.twistAngle) < 1e-9,
              vport.viewCenter.x.isFinite,
              vport.viewCenter.y.isFinite,
              vport.viewHeight.isFinite,
              vport.viewHeight > 1e-9 else { return nil }
        let center = yflip(vport.viewCenter)
        return SavedModelView(
            centerX: center.x, centerY: center.y, height: vport.viewHeight)
    }

    // MARK: - ACAD_TABLE -> DataTableData

    /// Maps an ACAD_TABLE alignment code (1...9: TL TC TR / ML MC MR / BL BC BR)
    /// to horizontal/vertical alignment, matching DXFReader.tableAlignment.
    private static func tableAlignment(
        fromCode code: Int
    ) -> (horizontal: DataTableCellAlignment, vertical: DataTableCellVerticalAlignment) {
        let horizontal: DataTableCellAlignment
        switch (code - 1) % 3 {
        case 1: horizontal = .center
        case 2: horizontal = .right
        default: horizontal = .left
        }
        let vertical: DataTableCellVerticalAlignment
        switch code {
        case 1...3: vertical = .top
        case 7...9: vertical = .bottom
        default: vertical = .middle
        }
        return (horizontal, vertical)
    }

    private static func tableColumnName(_ index: Int) -> String {
        var value = index + 1
        var result = ""
        while value > 0 {
            value -= 1
            result.insert(Character(UnicodeScalar(65 + value % 26)!), at: result.startIndex)
            value /= 26
        }
        return result
    }

    internal static func buildDataTableData(
        from table: DWGTableEntityData,
        tableStyle: DWGTableStyleData?,
        styleNameByHandle: [UInt64: String],
        blockNameByHandle: [UInt64: String] = [:],
        attdefTagByHandle: [UInt64: String] = [:],
        displayBlockPrims: [CADPrimitive]
    ) -> DataTableData? {
        let safeRowCount = max(0, min(table.rows.count, 100_000))
        let safeColumnCount = max(0, min(table.columns.count, 256))
        guard safeRowCount > 0, safeColumnCount > 0 else { return nil }

        let validHeights = table.rows.prefix(safeRowCount).map { max(0.001, $0.height) }
        let validWidths = table.columns.prefix(safeColumnCount).map { max(0.001, $0.width) }

        // Compute merged spans and covered cell set from both R2010+
        // mergedRanges and legacy per-cell mergeWidth/mergeHeight/isMerged.
        let totalCells = safeRowCount * safeColumnCount
        var colSpans = [Int](repeating: 1, count: totalCells)
        var rowSpans = [Int](repeating: 1, count: totalCells)
        var coveredCells = Set<Int>()

        for range in table.mergedRanges {
            let top = max(0, min(range.topRow, safeRowCount - 1))
            let bottom = max(0, min(range.bottomRow, safeRowCount - 1))
            let left = max(0, min(range.leftCol, safeColumnCount - 1))
            let right = max(0, min(range.rightCol, safeColumnCount - 1))
            guard top <= bottom, left <= right else { continue }
            let anchorIdx = top * safeColumnCount + left
            colSpans[anchorIdx] = max(colSpans[anchorIdx], right - left + 1)
            rowSpans[anchorIdx] = max(rowSpans[anchorIdx], bottom - top + 1)
            for r in top...bottom {
                for c in left...right where r != top || c != left {
                    coveredCells.insert(r * safeColumnCount + c)
                }
            }
        }

        for r in 0..<safeRowCount {
            let rowCells = table.rows[r].cells
            for c in 0..<min(safeColumnCount, rowCells.count) {
                let cell = rowCells[c]
                let idx = r * safeColumnCount + c
                if cell.isMerged {
                    coveredCells.insert(idx)
                }
                let spanC = max(1, min(cell.mergeWidth, safeColumnCount - c))
                let spanR = max(1, min(cell.mergeHeight, safeRowCount - r))
                if spanC > 1 || spanR > 1 {
                    colSpans[idx] = max(colSpans[idx], spanC)
                    rowSpans[idx] = max(rowSpans[idx], spanR)
                    for cr in r..<(r + spanR) {
                        for cc in c..<(c + spanC) where cr != r || cc != c {
                            coveredCells.insert(cr * safeColumnCount + cc)
                        }
                    }
                }
            }
        }

        // Row-role suppression flags for TABLESTYLE alignment inheritance.
        let titleSuppressed = (tableStyle?.titleSuppressed ?? false)
            || (table.legacyStyleOverride?.titleSuppressed ?? false)
        let headerSuppressed = (tableStyle?.headerSuppressed ?? false)
            || (table.legacyStyleOverride?.headerSuppressed ?? false)
        let titleRowIndex: Int? = titleSuppressed ? nil : 0
        let headerRowIndex: Int? = headerSuppressed ? nil : (titleSuppressed ? 0 : 1)

        func rowRoleAlignment(forRow rowIndex: Int) -> Int? {
            if rowIndex == titleRowIndex {
                return table.legacyStyleOverride?.rowAlignmentsBySlot[1]
                    ?? tableStyle?.titleRowStyle.alignment
            } else if rowIndex == headerRowIndex {
                return table.legacyStyleOverride?.rowAlignmentsBySlot[2]
                    ?? tableStyle?.headerRowStyle.alignment
            }
            return table.legacyStyleOverride?.rowAlignmentsBySlot[0]
                ?? tableStyle?.dataRowStyle.alignment
        }

        func resolvedAlignmentCode(rowIndex: Int, colIndex: Int, cell: DWGTableCellData?) -> Int? {
            let row = table.rows[rowIndex]
            let col = table.columns[colIndex]
            let primaryContent = cell?.contents.first(where: { $0.contentType == 1 })
                ?? cell?.contents.first
            if let code = primaryContent?.format?.explicitAlignment() { return code }
            if let code = cell?.style?.explicitAlignment() { return code }
            if let code = row.style?.explicitAlignment() { return code }
            if let code = col.style?.explicitAlignment() { return code }
            if let code = table.baseStyle?.explicitAlignment() { return code }
            if let cellStyleID = cell?.styleID, cellStyleID != 0,
               let code = tableStyle?.namedCellStylesByID[cellStyleID]?.cellStyle?.explicitAlignment() {
                return code
            }
            if row.styleID != 0,
               let code = tableStyle?.namedCellStylesByID[row.styleID]?.cellStyle?.explicitAlignment() {
                return code
            }
            return rowRoleAlignment(forRow: rowIndex)
        }

        // Gather explicit text height & text style from cells/rows/cols/baseStyle.
        var firstExplicitHeight: Double?
        var firstExplicitStyleName: String?
        outer: for r in 0..<safeRowCount {
            let row = table.rows[r]
            for c in 0..<safeColumnCount {
                let col = table.columns[c]
                let cell = c < row.cells.count ? row.cells[c] : nil
                let primaryContent = cell?.contents.first(where: { $0.contentType == 1 })
                    ?? cell?.contents.first
                if firstExplicitHeight == nil {
                    firstExplicitHeight = primaryContent?.format?.explicitTextHeight()
                        ?? cell?.style?.explicitTextHeight()
                        ?? row.style?.explicitTextHeight()
                        ?? col.style?.explicitTextHeight()
                        ?? table.baseStyle?.explicitTextHeight()
                }
                if firstExplicitStyleName == nil {
                    let styleHandle = primaryContent?.format?.explicitTextStyleHandle()
                        ?? cell?.style?.explicitTextStyleHandle()
                        ?? row.style?.explicitTextStyleHandle()
                        ?? col.style?.explicitTextStyleHandle()
                        ?? table.baseStyle?.explicitTextStyleHandle()
                    if let h = styleHandle, let name = styleNameByHandle[h], !name.isEmpty {
                        firstExplicitStyleName = name
                    }
                }
                if firstExplicitHeight != nil && firstExplicitStyleName != nil {
                    break outer
                }
            }
        }

        // Recover missing text height/style from the *T display block, mirroring
        // DXFReader.parseTable.
        if firstExplicitHeight == nil || firstExplicitStyleName == nil {
            for prim in displayBlockPrims {
                guard case .text(_, _, let h, _, let style, _, _, _, _) = prim,
                      h > 1e-9 else { continue }
                if firstExplicitHeight == nil { firstExplicitHeight = h }
                if firstExplicitStyleName == nil, let style, !style.isEmpty {
                    firstExplicitStyleName = style
                }
                if firstExplicitHeight != nil && firstExplicitStyleName != nil { break }
            }
        }

        let defaultRowHeight = validHeights.first
            ?? firstExplicitHeight.map { max(0.001, $0 * 1.5) }
            ?? 2.0
        let defaultColumnWidth = validWidths.first ?? 5.0
        let textHeight = firstExplicitHeight
            ?? (tableStyle?.dataRowStyle.textHeight).flatMap { $0 > 1e-9 ? $0 : nil }
            ?? max(0.1, defaultRowHeight * 0.6)

        // Precompute alignments so column defaults can match visible cells.
        var cellAlignments = [(horizontal: DataTableCellAlignment, vertical: DataTableCellVerticalAlignment)?](
            repeating: nil, count: totalCells)
        for r in 0..<safeRowCount {
            let rowCells = table.rows[r].cells
            for c in 0..<safeColumnCount {
                let cell = c < rowCells.count ? rowCells[c] : nil
                if let code = resolvedAlignmentCode(rowIndex: r, colIndex: c, cell: cell),
                   (1...9).contains(code) {
                    cellAlignments[r * safeColumnCount + c] = tableAlignment(fromCode: code)
                }
            }
        }

        var columns: [DataTableColumn] = []
        columns.reserveCapacity(safeColumnCount)
        for c in 0..<safeColumnCount {
            let visibleHorizontals = Set((0..<safeRowCount).compactMap { r -> DataTableCellAlignment? in
                let idx = r * safeColumnCount + c
                guard !coveredCells.contains(idx) else { return nil }
                return cellAlignments[idx]?.horizontal
            })
            let firstHorizontal = (0..<safeRowCount).compactMap { r in
                cellAlignments[r * safeColumnCount + c]?.horizontal
            }.first
            let colAlignment = visibleHorizontals.count == 1
                ? visibleHorizontals.first!
                : (firstHorizontal ?? .left)
            columns.append(DataTableColumn(
                name: tableColumnName(c),
                width: validWidths[c],
                alignment: colAlignment))
        }

        var rows: [DataTableRow] = []
        rows.reserveCapacity(safeRowCount)
        for r in 0..<safeRowCount {
            let rowCells = table.rows[r].cells
            var cells: [DataTableCell] = []
            cells.reserveCapacity(safeColumnCount)
            for c in 0..<safeColumnCount {
                let idx = r * safeColumnCount + c
                let rawCell = c < rowCells.count ? rowCells[c] : nil
                let primaryContent = rawCell?.contents.first(where: { $0.contentType == 1 })
                    ?? rawCell?.contents.first
                let fieldContent = rawCell?.contents.first(where: { $0.contentType == 2 })
                let blockContent = rawCell?.contents.first(where: { $0.contentType == 4 })
                let display = primaryContent?.value.displayText
                    ?? fieldContent?.value.displayText ?? ""
                let rawText = primaryContent?.value.rawText
                    ?? fieldContent?.value.rawText ?? ""
                let formula = rawText.hasPrefix("=") ? rawText : nil
                let covered = coveredCells.contains(idx)
                let align = cellAlignments[idx]
                var borders: [DataTableBorderEdge]? = nil
                if let styleBorders = rawCell?.style?.borders, !styleBorders.isEmpty {
                    borders = styleBorders.map { b in
                        DataTableBorderEdge(
                            edge: b.edge, borderType: b.borderType,
                            color: resolveColor(b.color, layerColor: nil),
                            lineWeight: b.lineWeight,
                            visible: b.invisible == 0,
                            doubleSpacing: b.doubleSpacing)
                    }
                }
                var blockRef: DataTableBlockReference? = nil
                if let block = blockContent?.block {
                    // Attribute handles resolve to ATTDEF tags so the
                    // writer can re-resolve live handles; unknown
                    // handles keep an opaque hex key (values preserved).
                    let keys = block.attributeHandles.map {
                        attdefTagByHandle[$0] ?? String($0, radix: 16)
                    }
                    blockRef = DataTableBlockReference(
                        blockName: blockNameByHandle[block.blockHandle] ?? "",
                        scale: block.scale,
                        attributeValues: Dictionary(
                            uniqueKeysWithValues: zip(keys, block.attributeValues)))
                }
                // Per-cell text overrides (style handle resolved via
                // styleNameByHandle; the writer maps names to handles).
                let cellFormat = primaryContent?.format
                let cellHeight = cellFormat?.explicitTextHeight()
                    ?? rawCell?.style?.explicitTextHeight()
                var cellStyleName: String?
                if let handle = cellFormat?.explicitTextStyleHandle()
                    ?? rawCell?.style?.explicitTextStyleHandle() {
                    cellStyleName = styleNameByHandle[handle]
                }
                cells.append(DataTableCell(
                    columnID: columns[c].id,
                    value: display.isEmpty ? .empty : .string(display),
                    formulaExpression: formula,
                    cachedDisplayText: display.isEmpty ? nil : display,
                    rowSpan: covered ? 1 : rowSpans[idx],
                    colSpan: covered ? 1 : colSpans[idx],
                    coveredByMerge: covered,
                    horizontalAlignment: align?.horizontal,
                    verticalAlignment: align?.vertical ?? .middle,
                    borders: borders,
                    blockContent: blockRef,
                    isFieldContent: fieldContent != nil,
                    textHeight: cellHeight,
                    textStyleName: cellStyleName))
            }
            rows.append(DataTableRow(cells: cells))
        }

        let horizontalMargin = table.legacyStyleOverride?.horizontalCellMargin
            ?? tableStyle?.horizontalMargin
        let verticalMargin = table.legacyStyleOverride?.verticalCellMargin
            ?? tableStyle?.verticalMargin
        let defaultTableAlignment = tableStyle?.dataRowStyle.alignment
            .flatMap { (1...9).contains($0) ? tableAlignment(fromCode: $0).horizontal : nil }
            ?? columns.first?.alignment
            ?? .left

        var breakSettings: DataTableBreakSettings?
        // Present-but-all-default break blocks (what ODA/AutoCAD
        // emit for unbroken tables) decode to nil: only real break
        // content counts as enabled.
        if let breaks = table.breakData,
           breaks.options != 0 || breaks.flowDirection != 0
            || !breaks.segments.isEmpty {
            let rangeByPosition = Dictionary(
                uniqueKeysWithValues: breaks.ranges.map {
                    ("\($0.position.x),\($0.position.y),\($0.position.z)",
                     (Int($0.startRow), Int($0.endRow)))
                })
            breakSettings = DataTableBreakSettings(
                enabled: true, options: breaks.options,
                flowDirection: breaks.flowDirection, spacing: breaks.spacing,
                segments: breaks.segments.map { seg in
                    let key = "\(seg.position.x),\(seg.position.y),\(seg.position.z)"
                    let (startRow, endRow) = rangeByPosition[key] ?? (0, 0)
                    return DataTableBreakSegmentData(
                        position: seg.position, height: seg.height,
                        startRow: startRow, endRow: endRow)
                })
        }
        return DataTableData(
            columns: columns,
            rows: rows,
            title: nil,
            rowHeights: Array(validHeights),
            defaultRowHeight: defaultRowHeight,
            defaultColumnWidth: defaultColumnWidth,
            headerRowCount: 0,
            cellMargin: 0,
            horizontalTextMargin: horizontalMargin,
            verticalTextMargin: verticalMargin,
            textHeight: textHeight,
            textStyleName: firstExplicitStyleName,
            textColor: nil,
            gridColor: nil,
            gridLineWeight: nil,
            headerFillColor: nil,
            backgroundFillColor: nil,
            cellAlignment: defaultTableAlignment,
            tableStyleName: tableStyle?.name.isEmpty == false ? tableStyle?.name : nil,
            breakSettings: breakSettings,
            hasLinkedData: table.hasLinkedData || !table.fieldHandles.isEmpty)
    }

    // MARK: - Entity bodies -> primitives (DXF Y-flip conventions)

    private static func yflip(_ v: Vector3) -> Vector3 {
        Vector3(x: v.x, y: -v.y, z: v.z)
    }

    /// DWG/DXF planar-entity OCS point -> Zephyr internal point,
    /// mirroring DXFEntityConverter.cadPoint: OCS->WCS then Y-flip.
    /// Default extrusion (0,0,1) is a plain Y-flip.
    static func cadOCSPoint(_ point: Vector3, normal: Vector3) -> Vector3 {
        guard !DXFEntityConverter.isDefaultExtrusion(normal) else {
            return yflip(point)
        }
        return yflip(DXFEntityConverter.ocsToWcs(point, extrusion: normal))
    }

    /// Extrusion whose OCS->WCS map mirrors in-plane handedness
    /// (DXF bulge/angle mirror rule: non-default with negative Z).
    static func isMirroredOCS(_ normal: Vector3) -> Bool {
        !DXFEntityConverter.isDefaultExtrusion(normal) && normal.z < 0
    }

    private static func resolveColor(_ color: DWGColorValue, layerColor: ColorRGBA?) -> ColorRGBA? {
        switch color {
        case .byLayer: return layerColor
        case .byBlock, .none: return nil
        case .index(256): return layerColor // ByLayer sentinel
        case .index(0): return nil // ByBlock sentinel
        case .index(let i): return DXFColorTable.aciToRGBA(Int32(i), color24: -1)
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
        case .table(let data, let origin, _): return .table(data: data, origin: origin, color: resolved)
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
        _ body: DWGDecodedEntity.Body, styleNameByHandle: [UInt64: String],
        textStyles: [String: CADTextStyle] = [:]
    ) -> [CADPrimitive] {
        switch body {
        case .prims(let prims), .lwpolyline(let prims, _):
            return prims
        case .text(let text):
            // Mirror DXFEntityConverter.convertText: clean formatting
            // codes, anchor fit/aligned text at the first point, and
            // handle mirrored extrusion planes.
            let cleaned = DXFEntityConverter.cleanTextFormatting(
                text.value, entityType: .tEXT)
            guard !cleaned.isEmpty else { return [] }
            let isFitAligned = text.horizontalAlignment == 3
                || text.horizontalAlignment == 5
            let useAlignment = !isFitAligned
                && (text.horizontalAlignment != 0 || text.verticalAlignment != 0)
            var pos = yflip(useAlignment ? text.alignmentPoint : text.insertionPoint)
            var angle = -text.rotation
            let mirrored = abs(text.normal.x) < 0.015625
                && abs(text.normal.y) < 0.015625 && text.normal.z < 0
            if mirrored {
                pos = Vector3(x: -pos.x, y: pos.y, z: pos.z)
                angle = .pi - angle
                while angle > .pi { angle -= 2 * .pi }
                while angle < -.pi { angle += 2 * .pi }
            }
            let styleName = styleNameByHandle[text.styleHandle]
            let styleHeight = styleName.flatMap { textStyles[$0] }?.fixedHeight ?? 0
            return [.text(
                position: pos, text: cleaned,
                height: text.height > 0 ? text.height : (styleHeight > 0 ? styleHeight : 2.5),
                rotation: angle,
                style: styleName,
                alignH: Int(text.horizontalAlignment),
                alignV: Int(text.verticalAlignment),
                mtextWidth: nil)]
        case .mtext(let mtext):
            // Same cleaned display string the DXF converter puts in the
            // prim (formatting codes live in dxf.mtextRaw /
            // dxf.formattedText, never in the prim text).
            let cleaned = DXFEntityConverter.cleanTextFormatting(
                mtext.value, entityType: .mTEXT)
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
            let mStyleName = styleNameByHandle[mtext.styleHandle]
            let mStyleHeight = mStyleName.flatMap { textStyles[$0] }?.fixedHeight ?? 0
            return [.text(
                position: yflip(mtext.insertionPoint), text: cleaned,
                height: mtext.height > 0 ? mtext.height : (mStyleHeight > 0 ? mStyleHeight : 2.5),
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
        case .table(let data, let origin, let col):
            return .table(data: data, origin: shift(origin), color: col)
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
            let point = DWGEntityDecoders.readPoint(reader)
            return .prims([.point(
                position: cadOCSPoint(point.location, normal: point.normal))])
        case DWGObjectType.line:
            let line = DWGEntityDecoders.readLine(reader, r13_14Only: r13_14Only)
            return .prims([.line(start: yflip(line.start), end: yflip(line.end))])
        case DWGObjectType.circle:
            let circle = DWGEntityDecoders.readCircle(reader)
            return .prims([.circle(
                center: cadOCSPoint(circle.center, normal: circle.normal),
                radius: circle.radius)])
        case DWGObjectType.arc:
            let arc = DWGEntityDecoders.readArc(reader)
            // Angles mirror DXFEntityConverter.arcPrimitiveAngles:
            // planar negative-Z extrusion remaps start/end through
            // pi - angle (swapped) before the internal Y-flip swap.
            var start = arc.startAngle
            var end = arc.endAngle
            let mirroredPlanar = abs(arc.normal.x) < 0.015625
                && abs(arc.normal.y) < 0.015625 && arc.normal.z < 0
            if mirroredPlanar {
                start = .pi - arc.endAngle
                end = .pi - arc.startAngle
            }
            return .prims([.arc(
                center: cadOCSPoint(arc.center, normal: arc.normal),
                radius: arc.radius,
                startAngle: -end, endAngle: -start)])
        case DWGObjectType.solid:
            let solid = DWGEntityDecoders.readSolid(reader)
            return .prims([.fillPolygon(
                points: solid.corners.map {
                    cadOCSPoint($0, normal: solid.normal)
                })])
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
            let hatchMirrored = isMirroredOCS(hatch.normal)
            let hatchDefaultOCS = DXFEntityConverter.isDefaultExtrusion(hatch.normal)
            func flippedLoop(_ loop: CADPolyline) -> CADPolyline {
                CADPolyline(
                    vertices: loop.vertices.map { v in
                        // Loop points are OCS at the hatch elevation;
                        // the default-extrusion path keeps z verbatim
                        // exactly like before.
                        let raw = hatchDefaultOCS
                            ? v.position
                            : Vector3(x: v.position.x, y: v.position.y, z: hatch.elevation)
                        return CADPolylineVertex(
                            position: cadOCSPoint(raw, normal: hatch.normal),
                            bulge: hatchMirrored ? v.bulge : -v.bulge,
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
            let cadAngle = -hatch.patternAngle
            // Register the embedded definition lines exactly like the
            // DXF converter: rendering resolves patterns by registry
            // key, so a plain DWG pattern name alone renders as the
            // unknown-pattern fallback (sparse lines or LOD solid).
            let pattern = hatch.isSolid
                ? "SOLID"
                : DXFEntityConverter.hatchPatternName(
                    fallback: hatch.patternName,
                    patternLines: hatch.patternLines,
                    hatchScale: hatch.patternScale,
                    boundaryTransform: .identity,
                    hatchAngle: cadAngle)
            var prims: [CADPrimitive] = regions.map { region in
                .hatchPath(
                    boundary: region.outer,
                    holes: region.holes,
                    pattern: pattern,
                    scale: hatch.patternScale > 0 ? hatch.patternScale : 1,
                    angle: cadAngle)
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
                return .prims([.point(
                    position: cadOCSPoint(lw.vertices[0].position, normal: lw.normal))])
            }
            let mirrored = isMirroredOCS(lw.normal)
            let path = CADPolyline(
                vertices: lw.vertices.map { v in
                    CADPolylineVertex(
                        position: cadOCSPoint(v.position, normal: lw.normal),
                        bulge: mirrored ? v.bulge : -v.bulge,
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
