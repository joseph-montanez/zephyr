import Foundation

// =========================================================================
// MARK: - DXFImporter
// Pure Swift DXF import.
// =========================================================================

public enum DXFDrawingViewKind: Sendable, Equatable { case model, sheet }

public struct DXFDrawingView: Sendable {
    public let name: String
    public let kind: DXFDrawingViewKind
    public let entities: [CADEntity]
    public let backgroundColor: ColorRGBA?
    public let layoutSettings: CADLayoutSettings?
    /// Paper-space selection groups owned by this view (model views carry
    /// model-space groups). Projected model copies never join groups.
    public let groups: [CADGroup]
    /// Full plot settings for this view (paper + device/scale/flags).
    public let plotSettings: CADPlotSettings?
    public let viewportOverrides: ViewportOverrideMap
    /// Full viewport definitions (incl. OFF + locked) from native
    /// VIEWPORT entities; survives even when a viewport projects no
    /// geometry (OFF) and thus leaves no xdata trace.
    public let storedViewportDefinitions: [DXFImporter.SheetViewport]

    public init(
        name: String,
        kind: DXFDrawingViewKind,
        entities: [CADEntity],
        backgroundColor: ColorRGBA? = nil,
        layoutSettings: CADLayoutSettings? = nil,
        groups: [CADGroup] = [],
        plotSettings: CADPlotSettings? = nil,
        viewportOverrides: ViewportOverrideMap = [:],
        storedViewportDefinitions: [DXFImporter.SheetViewport] = []
    ) {
        self.name = name
        self.kind = kind
        self.entities = entities
        self.backgroundColor = backgroundColor
        self.layoutSettings = layoutSettings
        self.groups = groups
        self.plotSettings = plotSettings
        self.viewportOverrides = viewportOverrides
        self.storedViewportDefinitions = storedViewportDefinitions
    }
}

/// An external reference declared by the imported file. The importer
/// creates the descriptor CADBlock; resolving/loading the referenced
/// file is the XrefLoader's job (the importer does no recursive I/O).
public struct DXFPendingXref: Sendable, Equatable {
    public let blockHandle: UUID
    public let blockName: String
    public let savedPath: String
    public let isOverlay: Bool

    public init(blockHandle: UUID, blockName: String, savedPath: String, isOverlay: Bool) {
        self.blockHandle = blockHandle
        self.blockName = blockName
        self.savedPath = savedPath
        self.isOverlay = isOverlay
    }
}

public struct DXFImportResult: Sendable {
    public let layers: [Layer]; public let blocks: [CADBlock]; public let entities: [CADEntity]
    public let textStyles: [String: CADTextStyle]; public let linetypePatterns: [String: [Double]]
    public var textStyleFonts: [String: String] {
        Dictionary(textStyles.values.map { ($0.name, $0.fontFile) }, uniquingKeysWith: { first, _ in first })
    }
    public let dimensionStyles: [String: CADDimensionStyle]
    public let leaderStyles: [String: CADLeaderStyle]
    public let mlineStyles: [String: CADMlineStyle]
    public let views: [DXFDrawingView]
    public let roundTripPayload: DXFRoundTripPayload?
    /// Source drawing's $INSBASE (insertion base point), converted to
    /// Zephyr internal coordinates (Y negated, like all imported geometry).
    public let insBase: Vector3
    /// Source drawing's $INSUNITS code (0 = unspecified).
    public let insUnits: Int
    /// Xref definitions found in the source, awaiting resolution by the
    /// XrefLoader (their CADBlocks are in `blocks` with empty geometry).
    public let pendingXrefs: [DXFPendingXref]
    /// Referenced-media definitions (IMAGEDEF / PDFDEFINITION).
    public let imageDefinitions: [CADImageDefinition]
    public let pdfDefinitions: [CADPdfDefinition]
    /// Selection groups rebuilt from ZEPHYR_GROUP appID records.
    /// Model-space groups; each sheet view carries its own paper-space
    /// groups on `DXFDrawingView.groups`.
    public let groups: [CADGroup]
    /// Source drawing's $PSLTSCALE (paper-space linetype scale, 0 or 1).
    /// Defaults to 1 when the header omits it, matching AutoCAD.
    public let paperSpaceLinetypeScale: Int
    /// Source drawing's $PSTYLEMODE (plot-style mode, 0 = .stb, 1 = .ctb).
    /// Defaults to 1 when the header omits it, matching AutoCAD.
    public let pstyleMode: Int
    /// The `*ACTIVE` VPORT camera (Model-space saved view), in Zephyr
    /// world coordinates. Nil when the file carries no usable record
    /// (absent, non-plan view direction, twisted, or non-finite/height).
    /// The open flow restores it only if it also overlaps the content.
    public let modelSavedView: SavedModelView?
    /// Named page setups (standalone PLOTSETTINGS, owner = ACAD_PLOTSETTINGS).
    /// Empty for files without named setups; `<None>` layouts carry no entry.
    public let namedPageSetups: [CADNamedPageSetup]
    /// Source unit when the $INSUNITS code maps to a Zephyr unit.
    public var sourceUnit: CADUnit? { CADUnit(dxfINSUNITS: insUnits) }
    public init(layers: [Layer], blocks: [CADBlock], entities: [CADEntity],
                textStyles: [String: CADTextStyle], linetypePatterns: [String: [Double]],
                dimensionStyles: [String: CADDimensionStyle],
                leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard],
                mlineStyles: [String: CADMlineStyle] = ["Standard": .standard],
                views: [DXFDrawingView],
                roundTripPayload: DXFRoundTripPayload? = nil,
                insBase: Vector3 = .zero,
                insUnits: Int = 0,
                pendingXrefs: [DXFPendingXref] = [],
                imageDefinitions: [CADImageDefinition] = [],
                pdfDefinitions: [CADPdfDefinition] = [],
                groups: [CADGroup] = [],
                paperSpaceLinetypeScale: Int = 1,
                pstyleMode: Int = 1,
                namedPageSetups: [CADNamedPageSetup] = [],
                modelSavedView: SavedModelView? = nil) {
        self.layers = layers; self.blocks = blocks; self.entities = entities
        self.textStyles = textStyles; self.linetypePatterns = linetypePatterns
        self.dimensionStyles = dimensionStyles
        self.leaderStyles = leaderStyles.isEmpty ? ["Standard": .standard] : leaderStyles
        self.mlineStyles = mlineStyles.isEmpty ? ["Standard": .standard] : mlineStyles
        self.views = views
        self.roundTripPayload = roundTripPayload
        self.insBase = insBase
        self.insUnits = insUnits
        self.pendingXrefs = pendingXrefs
        self.imageDefinitions = imageDefinitions
        self.pdfDefinitions = pdfDefinitions
        self.groups = groups
        self.paperSpaceLinetypeScale = paperSpaceLinetypeScale
        self.pstyleMode = (pstyleMode == 0) ? 0 : 1
        self.namedPageSetups = namedPageSetups
        self.modelSavedView = modelSavedView
    }

    public init(layers: [Layer], blocks: [CADBlock], entities: [CADEntity],
                textStyleFonts: [String: String], linetypePatterns: [String: [Double]],
                dimensionStyles: [String: CADDimensionStyle],
                leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard],
                views: [DXFDrawingView],
                roundTripPayload: DXFRoundTripPayload? = nil) {
        let styles = Dictionary(uniqueKeysWithValues: textStyleFonts.map { name, font in
            (name, CADTextStyle(name: name, fontFile: font).normalized)
        })
        self.init(
            layers: layers,
            blocks: blocks,
            entities: entities,
            textStyles: styles.isEmpty ? ["Standard": .standard] : styles,
            linetypePatterns: linetypePatterns,
            dimensionStyles: dimensionStyles,
            leaderStyles: leaderStyles,
            views: views,
            roundTripPayload: roundTripPayload)
    }
}

public enum DXFImporter {

    private static func normalizedLeaderBlockKey(_ name: String) -> String {
        name.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func leaderArrowhead(blockName: String?) -> CADLeaderArrowhead {
        guard let blockName else { return .closedFilled }
        let key = blockName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: " ", with: "")
        if key.isEmpty { return .closedFilled }
        switch key {
        case "_NONE", "NONE": return .none
        case "_CLOSEDFILLED", "CLOSEDFILLED", "_CLOSED", "CLOSED": return .closedFilled
        case "_CLOSEDBLANK", "CLOSEDBLANK": return .closedBlank
        case "_OPEN", "OPEN", "_OPEN30", "OPEN30", "_OPEN90", "OPEN90": return .open
        case "_DOT", "DOT", "_SMALL", "SMALL": return .dot
        case "_DOTBLANK", "DOTBLANK", "_SMALLBLANK", "SMALLBLANK": return .dotBlank
        case "_ARCHTICK", "ARCHTICK", "_ARCHITECTURALTICK", "ARCHITECTURALTICK": return .architecturalTick
        case "_OBLIQUE", "OBLIQUE": return .oblique
        case "_ORIGIN", "ORIGIN", "_ORIGIN2", "ORIGIN2": return .originIndicator
        case "_BOXFILLED", "BOXFILLED", "_BOX", "BOX": return .boxFilled
        case "_BOXBLANK", "BOXBLANK": return .boxBlank
        default: return .custom
        }
    }

    private struct DStyleOverrides {
        var arrowSize: Double?
        var tickSize: Double?
        var textOffset: Double?
        var dimScale: Double?
        var dimBlk: String?
        var dimBlk1: String?
        var dimBlk2: String?
        var dimLdrBlk: String?
        var dimLdrBlkHandle: UInt32?
        var dimBlkHandle: UInt32?
        var dimClrd: Int?
    }

    private static func dstyleOverrides(
        from extendedData: [(code: Int, value: Any)]
    ) -> DStyleOverrides {
        var result = DStyleOverrides()
        var isAcadData = false
        var isDStyleData = false
        var braceDepth = 0
        var pendingVariable: Int?

        for entry in extendedData {
            switch entry.code {
            case 1001:
                let name = (entry.value as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .uppercased()
                isAcadData = name == "ACAD"
                isDStyleData = false
                braceDepth = 0
                pendingVariable = nil

            case 1000 where isAcadData:
                let rawValue = (entry.value as? String) ?? ""
                let normalized = rawValue
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .uppercased()
                if braceDepth > 0, isDStyleData, let variable = pendingVariable {
                    switch variable {
                    case 5: result.dimBlk = rawValue
                    case 6: result.dimBlk1 = rawValue
                    case 7: result.dimBlk2 = rawValue
                    case 341: result.dimLdrBlk = rawValue
                    default: break
                    }
                    pendingVariable = nil
                } else {
                    isDStyleData = normalized == "DSTYLE"
                    braceDepth = 0
                    pendingVariable = nil
                }

            case 1002 where isDStyleData:
                guard let token = entry.value as? String else { continue }
                if token == "{" {
                    braceDepth += 1
                } else if token == "}" {
                    braceDepth = max(0, braceDepth - 1)
                    pendingVariable = nil
                }

            case 1005 where isDStyleData && braceDepth > 0:
                if let variable = pendingVariable {
                    let trimmed = ((entry.value as? String) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let parsedHandle = UInt32(trimmed, radix: 16) ?? 0
                    switch variable {
                    case 341: result.dimLdrBlkHandle = parsedHandle
                    case 342: result.dimBlkHandle = parsedHandle
                    default: break
                    }
                    pendingVariable = nil
                }

            case 1070 where isDStyleData && braceDepth > 0:
                let intValue: Int?
                if let value = entry.value as? Int {
                    intValue = value
                } else if let value = entry.value as? Int32 {
                    intValue = Int(value)
                } else {
                    intValue = nil
                }
                if let variable = pendingVariable {
                    if let intValue {
                        switch variable {
                        case 176: result.dimClrd = intValue
                        default: break
                        }
                    }
                    pendingVariable = nil
                } else {
                    pendingVariable = intValue
                }

            case 1040 where isDStyleData && braceDepth > 0,
                 1041 where isDStyleData && braceDepth > 0,
                 1042 where isDStyleData && braceDepth > 0:
                guard let variable = pendingVariable else { continue }
                let value: Double?
                if let number = entry.value as? Double {
                    value = number
                } else if let number = entry.value as? Int {
                    value = Double(number)
                } else if let number = entry.value as? Int32 {
                    value = Double(number)
                } else {
                    value = nil
                }
                if let value {
                    switch variable {
                    case 40:
                        result.dimScale = value
                    case 41:
                        result.arrowSize = value
                    case 142:
                        result.tickSize = value
                    case 147:
                        result.textOffset = value
                    default:
                        break
                    }
                }
                pendingVariable = nil

            default:
                if isDStyleData && braceDepth > 0 && pendingVariable != nil {
                    pendingVariable = nil
                }
            }
        }

        return result
    }

    private static func legacyLeaderDStyleOverrides(
        _ leader: DXFLeaderEntity
    ) -> DStyleOverrides {
        dstyleOverrides(from: leader.extendedData)
    }

    /// World/block-space offset from an anonymous `*D` dimension block's
    /// local origin to where AutoCAD places that block (`12/22/32` clonePoint).
    private static func dimensionCloneOffset(for dimension: DXFDimensionEntity) -> Vector3 {
        guard dimension.clonePoint.magnitudeSquared > 1e-24 else { return .zero }
        return cadPoint(
            dimension.clonePoint,
            extrusion: DXFEntityConverter.isDefaultExtrusion(dimension.extPoint)
                ? nil : dimension.extPoint)
    }

    private static func leaderTextAttachment(_ rawValue: Int) -> CADLeaderTextAttachment? {
        CADLeaderTextAttachment(rawValue: rawValue)
    }

    private static func leaderTextAlignment(_ rawValue: Int) -> CADLeaderTextAlignment {
        CADLeaderTextAlignment(rawValue: rawValue) ?? .left
    }

    private static func leaderTextAngleType(_ rawValue: Int) -> CADLeaderTextAngleType {
        CADLeaderTextAngleType(rawValue: rawValue) ?? .insertAngle
    }

    private static func leaderAttachmentDirection(_ rawValue: Int) -> CADLeaderTextAttachmentDirection {
        CADLeaderTextAttachmentDirection(rawValue: rawValue) ?? .horizontal
    }

    private struct StyledPrimitive {
        var primitive: CADPrimitive
        var style: CADPrimitiveStyle?
        var xdata: [String: XDataValue]
    }

    /// One floating paper-space viewport. Internal (not private) so sheet
    /// refresh in TabManager can re-project current model geometry through
    /// the same definitions import used.
    public struct SheetViewport: Sendable, Equatable, Hashable {
        let paperCenterX: Double
        let paperCenterY: Double
        let paperWidth: Double
        let paperHeight: Double
        let status: Int
        public let id: Int
        let viewCenterX: Double
        let viewCenterY: Double
        let viewTargetX: Double
        let viewTargetY: Double
        let viewHeight: Double
        let twistAngle: Double
        let layerName: String
        let stableID: String
        /// AutoCAD "Display Locked": pan/zoom inside this viewport is
        /// disabled; wheel input instead zooms the sheet.
        public let isLocked: Bool
        /// True when DXF group 340 (clip entity) or 90 bit 0x10000 is set.
        public let hasNonRectangularClip: Bool

        init(
            paperCenterX: Double, paperCenterY: Double,
            paperWidth: Double, paperHeight: Double,
            status: Int, id: Int,
            viewCenterX: Double, viewCenterY: Double,
            viewTargetX: Double, viewTargetY: Double,
            viewHeight: Double, twistAngle: Double,
            layerName: String,
            stableID: String = UUID().uuidString,
            isLocked: Bool = false,
            hasNonRectangularClip: Bool = false
        ) {
            self.paperCenterX = paperCenterX
            self.paperCenterY = paperCenterY
            self.paperWidth = paperWidth
            self.paperHeight = paperHeight
            self.status = status
            self.id = id
            self.viewCenterX = viewCenterX
            self.viewCenterY = viewCenterY
            self.viewTargetX = viewTargetX
            self.viewTargetY = viewTargetY
            self.viewHeight = viewHeight
            self.twistAngle = twistAngle
            self.layerName = layerName
            self.stableID = stableID
            self.isLocked = isLocked
            self.hasNonRectangularClip = hasNonRectangularClip
        }

        init(_ source: DXFViewportEntity, normalizedID: Int? = nil) {
            let resolvedID = normalizedID ?? source.vpID
            paperCenterX = source.basePoint.x
            paperCenterY = source.basePoint.y
            paperWidth = source.psWidth
            paperHeight = source.psHeight
            status = source.vpStatus
            id = resolvedID
            viewCenterX = source.centerPX
            viewCenterY = source.centerPY
            viewTargetX = source.viewTarget.x
            viewTargetY = source.viewTarget.y
            viewHeight = source.viewHeight
            twistAngle = source.twistAngle * .pi / 180.0
            layerName = source.layer
            stableID = source.stableID.isEmpty
                ? ViewportIdentity.fallbackKey(viewportNumber: resolvedID)
                : source.stableID
            isLocked = source.displayLocked
            hasNonRectangularClip = source.clipEntityHandle != 0
                || (source.vpStatusFlags & 0x10000) != 0
        }

        var isUsable: Bool {
            status != 0
                && paperWidth > 1e-9
                && paperHeight > 1e-9
                && viewHeight > 1e-9
        }

        var isSystemViewport: Bool {
            id > 0 ? id == 1 : status == 1
        }

        /// Paper-space scale: paper units per model unit.
        public var scale: Double {
            guard viewHeight > 1e-9 else { return 1 }
            return paperHeight / viewHeight
        }

        /// Paper-space frame in Zephyr world coordinates (Y-negated, like all
        /// imported geometry): `paperCenterY` stores the DXF Y-up value, and
        /// the negation here converts to world, matching
        /// `modelToPaperTransform` output and `containsPaperPoint` input.
        /// Do NOT negate again when drawing or picking: pass straight through.
        var paperRect: (minX: Double, minY: Double, maxX: Double, maxY: Double) {
            let minX = paperCenterX - paperWidth / 2.0
            let maxX = paperCenterX + paperWidth / 2.0
            let minY = -paperCenterY - paperHeight / 2.0
            let maxY = -paperCenterY + paperHeight / 2.0
            return (minX, minY, maxX, maxY)
        }

        /// Model-space window shown through this viewport.
        var modelWindow: (minX: Double, minY: Double, maxX: Double, maxY: Double) {
            let scaleValue = scale
            let modelWidth = paperWidth / scaleValue
            let centerX = viewTargetX + viewCenterX
            let centerY = -(viewTargetY + viewCenterY)
            return (
                centerX - modelWidth / 2.0,
                centerY - viewHeight / 2.0,
                centerX + modelWidth / 2.0,
                centerY + viewHeight / 2.0)
        }

        func containsPaperPoint(x: Double, y: Double) -> Bool {
            let rect = paperRect
            return x >= rect.minX && x <= rect.maxX
                && y >= rect.minY && y <= rect.maxY
        }

        /// One-line inspector for command-line feedback (MVIEW list/
        /// select, click-to-pick). Shared so every surface reports the
        /// same rect/center/scale/twist text.
        public var detailDescription: String {
            let rect = paperRect
            func fmt(_ v: Double) -> String { String(format: "%.4g", v) }
            let lockBit = isLocked ? " locked=1" : ""
            return "id=\(id) rect=(\(fmt(rect.minX)), \(fmt(rect.minY)))-(\(fmt(rect.maxX)), \(fmt(rect.maxY))) scale=1:\(fmt(scale)) twist=\(fmt(twistAngle * 180.0 / .pi))deg\(lockBit)"
        }

        private func copy(
            paperCenterX: Double? = nil, paperCenterY: Double? = nil,
            paperWidth: Double? = nil, paperHeight: Double? = nil,
            status: Int? = nil, viewHeight: Double? = nil,
            twistAngle: Double? = nil, layerName: String? = nil,
            isLocked: Bool? = nil
        ) -> SheetViewport {
            SheetViewport(
                paperCenterX: paperCenterX ?? self.paperCenterX,
                paperCenterY: paperCenterY ?? self.paperCenterY,
                paperWidth: paperWidth ?? self.paperWidth,
                paperHeight: paperHeight ?? self.paperHeight,
                status: status ?? self.status, id: id,
                viewCenterX: viewCenterX, viewCenterY: viewCenterY,
                viewTargetX: viewTargetX, viewTargetY: viewTargetY,
                viewHeight: viewHeight ?? self.viewHeight,
                twistAngle: twistAngle ?? self.twistAngle,
                layerName: layerName ?? self.layerName,
                stableID: stableID,
                isLocked: isLocked ?? self.isLocked,
                hasNonRectangularClip: hasNonRectangularClip)
        }

        func withStatus(_ newStatus: Int) -> SheetViewport {
            copy(status: newStatus)
        }

        func withScale(_ newScale: Double) -> SheetViewport {
            guard newScale > 1e-9 else { return self }
            return copy(viewHeight: paperHeight / newScale)
        }

        func withViewTarget(x: Double, y: Double) -> SheetViewport {
            SheetViewport(
                paperCenterX: paperCenterX, paperCenterY: paperCenterY,
                paperWidth: paperWidth, paperHeight: paperHeight,
                status: status, id: id,
                viewCenterX: viewCenterX, viewCenterY: viewCenterY,
                viewTargetX: x, viewTargetY: y,
                viewHeight: viewHeight, twistAngle: twistAngle,
                layerName: layerName,
                stableID: stableID,
                isLocked: isLocked,
                hasNonRectangularClip: hasNonRectangularClip)
        }

        func withTwistDegrees(_ degrees: Double) -> SheetViewport {
            copy(twistAngle: degrees * .pi / 180.0)
        }

        func withLocked(_ locked: Bool) -> SheetViewport {
            copy(isLocked: locked)
        }

        /// Move the paper frame (center in world/display coords, like mouse
        /// picks and `containsPaperPoint`; stored negated, as imported).
        func withPaperCenter(x: Double, y: Double) -> SheetViewport {
            copy(paperCenterX: x, paperCenterY: -y)
        }

        /// Resize the paper frame; the model window follows the new aspect
        /// (scale preserved, view height re-derived for the new height).
        func withPaperSize(width: Double, height: Double) -> SheetViewport {
            guard width > 1e-9, height > 1e-9 else { return self }
            return copy(paperWidth: width, paperHeight: height, viewHeight: height / scale)
        }

        func withLayerName(_ name: String) -> SheetViewport {
            copy(layerName: name)
        }

        var modelToPaperTransform: Transform3D {
            let scale = paperHeight / viewHeight
            let centerX = viewTargetX + viewCenterX
            let centerY = viewTargetY + viewCenterY
            return Transform3D
                .translated(by: Vector3(x: paperCenterX, y: -paperCenterY, z: 0))
                .multiplying(by: .rotated(by: twistAngle))
                .multiplying(by: .scaled(by: Vector3(x: scale, y: scale, z: 1)))
                .multiplying(by: .translated(by: Vector3(x: -centerX, y: centerY, z: 0)))
        }

        func projectedXData(_ source: [String: XDataValue]) -> [String: XDataValue] {
            var result = source
            result["dxf.viewport.projected"] = .bool(true)
            result["dxf.viewport.paperCenterX"] = .double(paperCenterX)
            result["dxf.viewport.paperCenterY"] = .double(paperCenterY)
            result["dxf.viewport.paperWidth"] = .double(paperWidth)
            result["dxf.viewport.paperHeight"] = .double(paperHeight)
            result["dxf.viewport.status"] = .int(status)
            result["dxf.viewport.id"] = .int(id)
            result["dxf.viewport.viewCenterX"] = .double(viewCenterX)
            result["dxf.viewport.viewCenterY"] = .double(viewCenterY)
            result["dxf.viewport.viewTargetX"] = .double(viewTargetX)
            result["dxf.viewport.viewTargetY"] = .double(viewTargetY)
            result["dxf.viewport.viewHeight"] = .double(viewHeight)
            result["dxf.viewport.twistDegrees"] = .double(twistAngle * 180.0 / .pi)
            result["dxf.viewport.layer"] = .string(layerName)
            result["dxf.viewport.stableID"] = .string(stableID)
            result["dxf.viewport.locked"] = .bool(isLocked)
            if hasNonRectangularClip {
                result["dxf.viewport.nonRectClip"] = .bool(true)
            }
            return result
        }

        func intersects(_ entity: CADEntity) -> Bool {
            guard let box = entity.worldBoundingBox else { return false }
            let scale = paperHeight / viewHeight
            let modelWidth = paperWidth / scale
            let centerX = viewTargetX + viewCenterX
            let centerY = -(viewTargetY + viewCenterY)
            let minX = centerX - modelWidth / 2.0
            let maxX = centerX + modelWidth / 2.0
            let minY = centerY - viewHeight / 2.0
            let maxY = centerY + viewHeight / 2.0
            return box.max.x >= minX && box.min.x <= maxX
                && box.max.y >= minY && box.min.y <= maxY
        }
    }

    // MARK: - Legacy panned-viewport recentering (SHEET 5 UPHILL)

    /// Axis-aligned closed rectangle candidates (world coords) from loose
    /// model geometry: single `.line` quads, `.rect` primitives, and closed
    /// 4-corner `.polyline`/`.polygon` loops. ODA emits axis-aligned edges
    /// bit-exact, so grouping uses a tight absolute tolerance.
    static func legacyModelFrames(in entities: [CADEntity])
        -> [(minX: Double, minY: Double, maxX: Double, maxY: Double)] {
        let tol = 1e-6
        func quantize(_ v: Double) -> Double { (v / tol).rounded() * tol }
        var segments: [(Vector3, Vector3)] = []
        for entity in entities {
            guard let geom = entity.localGeometry else { continue }
            let t = entity.transform
            for prim in geom {
                switch prim {
                case .line(let a, let b, _):
                    segments.append((t.transformPoint(a), t.transformPoint(b)))
                case .rect(let origin, let size, _):
                    let o = t.transformPoint(origin)
                    let ex = t.transformPoint(Vector3(x: origin.x + size.x, y: origin.y, z: origin.z))
                    let ey = t.transformPoint(Vector3(x: origin.x, y: origin.y + size.y, z: origin.z))
                    let ee = t.transformPoint(Vector3(x: origin.x + size.x, y: origin.y + size.y, z: origin.z))
                    segments.append((o, ex)); segments.append((ex, ee))
                    segments.append((ee, ey)); segments.append((ey, o))
                case .polyline(let path, _):
                    let pts = path.vertices.map { t.transformPoint($0.position) }
                    guard pts.count >= 2 else { continue }
                    for i in 0..<(pts.count - 1) { segments.append((pts[i], pts[i + 1])) }
                    if path.isClosed, pts.count > 2 { segments.append((pts.last!, pts.first!)) }
                case .polygon(let points, _):
                    guard points.count >= 2 else { continue }
                    let pts = points.map { t.transformPoint($0) }
                    for i in 0..<pts.count { segments.append((pts[i], pts[(i + 1) % pts.count])) }
                default:
                    continue
                }
            }
        }
        // Axis-aligned segments, grouped into horizontals / verticals.
        var horiz: [(y: Double, x1: Double, x2: Double)] = []
        var vert: [(x: Double, y1: Double, y2: Double)] = []
        for (a, b) in segments {
            if abs(a.y - b.y) <= tol, abs(a.x - b.x) > tol {
                horiz.append((y: (a.y + b.y) * 0.5, x1: min(a.x, b.x), x2: max(a.x, b.x)))
            } else if abs(a.x - b.x) <= tol, abs(a.y - b.y) > tol {
                vert.append((x: (a.x + b.x) * 0.5, y1: min(a.y, b.y), y2: max(a.y, b.y)))
            }
        }
        // Index verticals by quantized x for O(1) side lookup.
        var vertByX: [Double: [(y1: Double, y2: Double)]] = [:]
        for v in vert {
            vertByX[quantize(v.x), default: []].append((y1: v.y1, y2: v.y2))
        }
        func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= tol }
        var rects: [(minX: Double, minY: Double, maxX: Double, maxY: Double)] = []
        var seen = Set<[Double]>()
        for i in horiz.indices {
            for j in (i + 1)..<horiz.count {
                let a = horiz[i], b = horiz[j]
                guard same(a.x1, b.x1), same(a.x2, b.x2) else { continue }
                let bot = min(a.y, b.y), top = max(a.y, b.y)
                guard top - bot > tol else { continue }
                for side in [a.x1, a.x2] {
                    guard let spans = vertByX[quantize(side)] else { continue }
                    for s in spans {
                        let lo = min(s.y1, s.y2), hi = max(s.y1, s.y2)
                        guard same(lo, bot), same(hi, top) else { continue }
                        let key = [quantize(a.x1), quantize(bot), quantize(a.x2), quantize(top)]
                        if seen.insert(key).inserted {
                            rects.append((minX: a.x1, minY: bot, maxX: a.x2, maxY: top))
                        }
                    }
                }
            }
        }
        return rects
    }

    /// Recenters panned legacy floating viewports on the model title frame.
    /// Fires only when every gate holds (centred Window/Fit sheet, one
    /// usable floating top-view viewport with zero target/twist, a model
    /// frame matching the model window within 5% whose centre offset is in
    /// (0.1%, 10%], with any runner-up frame at >= 25%); otherwise returns
    /// the input untouched. The 0.1% floor keeps centred sheets byte-stable
    /// (their view centres routinely sit ~1e-5 off from decimal dust, far
    /// below anything visible); only a real pan clears it. The paper frame
    /// never moves, so picking, frames, and writers stay put — only the
    /// projected view recenters.
    static func recenteredLegacyFloatingViewports(
        _ viewports: [SheetViewport],
        settings: CADPlotSettings?,
        modelEntities: [CADEntity],
        sheetName: String
    ) -> [SheetViewport] {
        guard viewports.count == 1, let vp = viewports.first else { return viewports }
        guard let ps = settings, ps.plotType == 4, ps.plotFlags & 4 != 0 else { return viewports }
        guard vp.twistAngle == 0, vp.viewTargetX == 0, vp.viewTargetY == 0 else { return viewports }
        let scale = vp.scale
        guard scale > 1e-9 else { return viewports }
        let modelWidth = vp.paperWidth / scale
        let modelHeight = vp.viewHeight
        guard modelWidth > 1e-9, modelHeight > 1e-9 else { return viewports }
        let centerX = vp.viewTargetX + vp.viewCenterX
        let centerY = -(vp.viewTargetY + vp.viewCenterY)
        // Candidate title frames: closed axis-aligned quads whose size
        // matches the model window within 5%. Model space routinely holds
        // several same-size frames (one detail per sheet), so uniqueness is
        // judged by centre offset, not by count: the nearest frame must be
        // panned (offset in (0, 10%]) while any runner-up stays well clear
        // (>= 25%). Two frames fighting over one viewport stays faithful
        // instead of guessing.
        let ranked = legacyModelFrames(in: modelEntities).compactMap { fr -> (rect: (minX: Double, minY: Double, maxX: Double, maxY: Double), ratio: Double)? in
            let w = fr.maxX - fr.minX, h = fr.maxY - fr.minY
            guard abs(w - modelWidth) / modelWidth <= 0.05,
                  abs(h - modelHeight) / modelHeight <= 0.05 else { return nil }
            let dx = (fr.minX + fr.maxX) * 0.5 - centerX
            let dy = (fr.minY + fr.maxY) * 0.5 - centerY
            return (fr, max(abs(dx) / modelWidth, abs(dy) / modelHeight))
        }.sorted { $0.ratio < $1.ratio }
        guard let best = ranked.first, best.ratio > 1e-3, best.ratio <= 0.10 else { return viewports }
        if ranked.count > 1, ranked[1].ratio < 0.25 { return viewports }
        let fr = best.rect
        let dx = (fr.minX + fr.maxX) * 0.5 - centerX
        let dy = (fr.minY + fr.maxY) * 0.5 - centerY
        print("[CADImporter] recentered legacy viewport id \(vp.id) on '\(sheetName)' by (\(dx), \(dy)) model units")
        return [SheetViewport(
            paperCenterX: vp.paperCenterX, paperCenterY: vp.paperCenterY,
            paperWidth: vp.paperWidth, paperHeight: vp.paperHeight,
            status: vp.status, id: vp.id,
            viewCenterX: vp.viewCenterX + dx, viewCenterY: vp.viewCenterY - dy,
            viewTargetX: vp.viewTargetX, viewTargetY: vp.viewTargetY,
            viewHeight: vp.viewHeight, twistAngle: vp.twistAngle,
            layerName: vp.layerName, stableID: vp.stableID, isLocked: vp.isLocked,
            hasNonRectangularClip: vp.hasNonRectangularClip)]
    }

    // Internal (not private): the native DWG builder shares this
    // synthetic fit-projection with the DXF sheet assembly.
    static func defaultLayoutProjection(
        layout: DXFLayoutEntry,
        effectivePlotSettings: CADPlotSettings? = nil,
        modelEntities: [CADEntity],
        header: DXFHeaderData
    ) -> Transform3D? {
        let epsilon = 1e-9
        let coordinateLimit = 1e18

        func validRange(_ minimum: Double, _ maximum: Double) -> Bool {
            minimum.isFinite && maximum.isFinite
                && abs(minimum) < coordinateLimit
                && abs(maximum) < coordinateLimit
                && maximum - minimum > epsilon
        }

        var modelBounds: BoundingBox3D?
        if validRange(header.extMin.x, header.extMax.x),
           validRange(header.extMin.y, header.extMax.y) {
            let first = Self.cadPoint(header.extMin)
            let second = Self.cadPoint(header.extMax)
            modelBounds = BoundingBox3D(
                min: Vector3(
                    x: min(first.x, second.x),
                    y: min(first.y, second.y),
                    z: min(first.z, second.z)),
                max: Vector3(
                    x: max(first.x, second.x),
                    y: max(first.y, second.y),
                    z: max(first.z, second.z)))
        }

        if modelBounds == nil {
            for entity in modelEntities {
                guard let bounds = entity.worldBoundingBox else { continue }
                modelBounds = modelBounds.map { $0.union(with: bounds) } ?? bounds
            }
        }

        guard let modelBounds,
              validRange(modelBounds.min.x, modelBounds.max.x),
              validRange(modelBounds.min.y, modelBounds.max.y) else {
            return nil
        }

        var paperMinX = layout.minimumLimits.x
        var paperMinY = layout.minimumLimits.y
        var paperMaxX = layout.maximumLimits.x
        var paperMaxY = layout.maximumLimits.y
        let limitsValid = validRange(paperMinX, paperMaxX) && validRange(paperMinY, paperMaxY)
        let isDefault12x9Limits = limitsValid && abs(paperMinX) < epsilon && abs(paperMinY) < epsilon
            && abs(paperMaxX - 12.0) < epsilon && abs(paperMaxY - 9.0) < epsilon

        if let ps = effectivePlotSettings, ps.paperWidthMM > 0, ps.paperHeightMM > 0,
           (!limitsValid || isDefault12x9Limits) {
            if let rects = PaperSheetGeometry.overlayRects(for: ps) {
                paperMinX = rects.paper.minX
                paperMinY = rects.paper.minY
                paperMaxX = rects.paper.maxX
                paperMaxY = rects.paper.maxY
            } else {
                let phys = PaperSheetGeometry.physicalSheetSize(for: ps)
                paperMinX = 0
                paperMinY = 0
                paperMaxX = phys.width
                paperMaxY = phys.height
            }
        } else if !limitsValid {
            paperMinX = 0
            paperMinY = 0
            paperMaxX = 12
            paperMaxY = 9
        }

        let paperWidth = paperMaxX - paperMinX
        let paperHeight = paperMaxY - paperMinY
        let modelWidth = modelBounds.max.x - modelBounds.min.x
        let modelHeight = modelBounds.max.y - modelBounds.min.y
        let scale = min(paperWidth / modelWidth, paperHeight / modelHeight) * 0.9
        guard scale.isFinite, scale > epsilon else { return nil }

        let paperCenter = Vector3(
            x: (paperMinX + paperMaxX) * 0.5,
            y: -(paperMinY + paperMaxY) * 0.5,
            z: 0)
        let modelCenter = modelBounds.center

        return Transform3D
            .translated(by: paperCenter)
            .multiplying(by: .scaled(by: Vector3(x: scale, y: scale, z: 1)))
            .multiplying(by: .translated(by: Vector3(
                x: -modelCenter.x,
                y: -modelCenter.y,
                z: -modelCenter.z)))
    }

    /// The `%.17g` dump of a transform used to tag projected geometry.
    ///
    /// Computed once per layout instead of once per entity: the value is identical for every entity
    /// projected through the same transform, and formatting 16 doubles per entity was the single
    /// largest cost in DXF import (~17 us x 75,938 entities on the 23 MB reference drawing).
    static func viewportProjectionString(_ projection: Transform3D) -> String {
        projection.rawElements.map { String(format: "%.17g", $0) }.joined(separator: ",")
    }

    static func syntheticViewportXData(
        _ source: [String: XDataValue],
        projectionString: String
    ) -> [String: XDataValue] {
        var result = source
        result["dxf.viewport.projected"] = .bool(true)
        result["dxf.viewport.synthetic"] = .bool(true)
        result["dxf.viewport.projection"] = .string(projectionString)
        return result
    }

    /// Viewport definitions recovered for one sheet: exact floating
    /// viewports (possibly empty) plus the synthetic fit transform when the
    /// sheet used the no-viewport fallback. Cached per drawing view so
    /// refresh does not rescan projected xdata on every activation.
    public struct SheetProjectionCache {
        var exactViewports: [SheetViewport] = []
        var syntheticProjection: Transform3D?
        var isEmpty: Bool { exactViewports.isEmpty && syntheticProjection == nil }
    }

    private static func sheetViewport(fromXData xdata: [String: XDataValue]) -> SheetViewport? {
        func dbl(_ key: String) -> Double? {
            switch xdata[key] {
            case .double(let v): return v
            case .int(let v): return Double(v)
            default: return nil
            }
        }
        func integer(_ key: String) -> Int? {
            switch xdata[key] {
            case .int(let v): return v
            case .double(let v): return Int(v)
            case .bool(let v): return v ? 1 : 0
            default: return nil
            }
        }
        guard integer("dxf.viewport.synthetic") != 1,
              let paperCenterX = dbl("dxf.viewport.paperCenterX"),
              let paperCenterY = dbl("dxf.viewport.paperCenterY"),
              let paperWidth = dbl("dxf.viewport.paperWidth"),
              let paperHeight = dbl("dxf.viewport.paperHeight"),
              let viewCenterX = dbl("dxf.viewport.viewCenterX"),
              let viewCenterY = dbl("dxf.viewport.viewCenterY"),
              let viewTargetX = dbl("dxf.viewport.viewTargetX"),
              let viewTargetY = dbl("dxf.viewport.viewTargetY"),
              let viewHeight = dbl("dxf.viewport.viewHeight") else { return nil }
        let id = integer("dxf.viewport.id") ?? 2
        let status = integer("dxf.viewport.status") ?? max(2, id)
        let twistDegrees = dbl("dxf.viewport.twistDegrees") ?? 0
        var layerName = "MODEL"
        if case .string(let value)? = xdata["dxf.viewport.layer"] { layerName = value }
        var stableID = ViewportIdentity.fallbackKey(viewportNumber: id)
        if case .string(let value)? = xdata["dxf.viewport.stableID"], !value.isEmpty { stableID = value }
        var isLocked = false
        if case .bool(let value)? = xdata["dxf.viewport.locked"] { isLocked = value }
        var hasNonRectangularClip = false
        if case .bool(let value)? = xdata["dxf.viewport.nonRectClip"] { hasNonRectangularClip = value }
        return SheetViewport(
            paperCenterX: paperCenterX, paperCenterY: paperCenterY,
            paperWidth: paperWidth, paperHeight: paperHeight,
            status: status, id: id,
            viewCenterX: viewCenterX, viewCenterY: viewCenterY,
            viewTargetX: viewTargetX, viewTargetY: viewTargetY,
            viewHeight: viewHeight,
            twistAngle: twistDegrees * .pi / 180.0,
            layerName: layerName,
            stableID: stableID,
            isLocked: isLocked,
            hasNonRectangularClip: hasNonRectangularClip)
    }

    /// Normalize floating VIEWPORT entities in a layout so every viewport
    /// gets a distinct positive ID (>= 2) and unique fallback `stableID`.
    /// AutoCAD sets group 69 (`vpID`) to `-1` on inactive layouts while
    /// keeping display-stack order in group 68 (`vpStatus`).
    static func normalizedFloatingViewports(
        from entities: [DXFEntity]
    ) -> [(source: DXFViewportEntity, viewport: SheetViewport)] {
        let rawFloating = entities.compactMap { $0 as? DXFViewportEntity }.filter {
            !($0.vpID > 0 ? $0.vpID == 1 : $0.vpStatus == 1)
        }
        var usedIDs: Set<Int> = [1]
        var assignedIDs = Array<Int?>(repeating: nil, count: rawFloating.count)
        for (i, entity) in rawFloating.enumerated() where entity.vpID > 1 && !usedIDs.contains(entity.vpID) {
            assignedIDs[i] = entity.vpID
            usedIDs.insert(entity.vpID)
        }
        var nextCandidate = 2
        for (i, entity) in rawFloating.enumerated() where assignedIDs[i] == nil {
            if entity.vpStatus > 1 && !usedIDs.contains(entity.vpStatus) {
                assignedIDs[i] = entity.vpStatus
                usedIDs.insert(entity.vpStatus)
            } else {
                while usedIDs.contains(nextCandidate) { nextCandidate += 1 }
                assignedIDs[i] = nextCandidate
                usedIDs.insert(nextCandidate)
            }
        }
        return zip(rawFloating, assignedIDs).map {
            (source: $0.0, viewport: SheetViewport($0.0, normalizedID: $0.1!))
        }
    }

    /// Recover a sheet's viewport definitions from its projected entities.
    /// Viewport parameters ride on every projected copy, so definitions
    /// survive EAB/DXF round-trips. Viewports that project zero entities
    /// (OFF) leave no xdata trace; they survive via the document's
    /// storedViewportDefinitions instead (DXF native VIEWPORT / EAB).
    public static func sheetProjectionCache(from entities: [CADEntity]) -> SheetProjectionCache {
        var cache = SheetProjectionCache()
        var signatures = Set<String>()
        for entity in entities where entity.isViewportProjected {
            if cache.syntheticProjection == nil,
               case .string(let raw)? = entity.xdata["dxf.viewport.projection"] {
                let values = raw.split(separator: ",").compactMap {
                    Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                if values.count == 16 {
                    cache.syntheticProjection = Transform3D(raw: values)
                }
            }
            guard let viewport = sheetViewport(fromXData: entity.xdata) else { continue }
            let signature = [
                String(viewport.id), String(viewport.status), viewport.stableID,
                String(format: "%.12g", viewport.paperCenterX),
                String(format: "%.12g", viewport.paperCenterY),
                String(format: "%.12g", viewport.paperWidth),
                String(format: "%.12g", viewport.paperHeight),
                String(format: "%.12g", viewport.viewCenterX),
                String(format: "%.12g", viewport.viewCenterY),
                String(format: "%.12g", viewport.viewTargetX),
                String(format: "%.12g", viewport.viewTargetY),
                String(format: "%.12g", viewport.viewHeight),
                String(format: "%.12g", viewport.twistAngle),
            ].joined(separator: "|")
            if signatures.insert(signature).inserted {
                cache.exactViewports.append(viewport)
            }
        }
        cache.exactViewports.sort { lhs, rhs in
            if lhs.id != rhs.id { return lhs.id < rhs.id }
            return lhs.status < rhs.status
        }
        return cache
    }

    /// Build fresh projected copies of `modelEntities` through a sheet's
    /// cached viewports, mirroring the import-time projection (bounds
    /// culling per viewport, draw order +1, viewport xdata tags). Xref
    /// inserts always project: their bounds can be empty until loaded.
    public static func projectedEntities(
        modelEntities: [CADEntity],
        cache: SheetProjectionCache,
        xrefBlockIDs: Set<UUID> = []
    ) -> [CADEntity] {
        var projected: [CADEntity] = []
        func appendProjected(_ modelEntity: CADEntity, projection: Transform3D, xdata: [String: XDataValue], viewport: SheetViewport? = nil) {
            var geometry = modelEntity.localGeometry ?? []
            var bbox = modelEntity.localBoundingBox
            // Trim single-line geometry to the viewport frame so projected
            // lines never draw or plot outside it (other primitive kinds
            // rely on the PDF clip path; screen spill for them is a
            // known limitation).
            if let viewport, geometry.count == 1,
               case .line(let lineStart, let lineEnd, let lineColor) = geometry[0],
               let trimmed = Self.trimmedLine(
                   start: lineStart, end: lineEnd,
                   modelTransform: modelEntity.transform,
                   projection: projection, viewport: viewport) {
                geometry = [.line(start: trimmed.0, end: trimmed.1, color: lineColor)]
                bbox = BoundingBox3D(
                    min: Vector3(
                        x: min(trimmed.0.x, trimmed.1.x),
                        y: min(trimmed.0.y, trimmed.1.y), z: 0),
                    max: Vector3(
                        x: max(trimmed.0.x, trimmed.1.x),
                        y: max(trimmed.0.y, trimmed.1.y), z: 0))
            } else if let viewport, geometry.count == 1,
                      case .line(let lineStart, let lineEnd, _) = geometry[0],
                      Self.trimmedLine(
                          start: lineStart, end: lineEnd,
                          modelTransform: modelEntity.transform,
                          projection: projection, viewport: viewport) == nil {
                // Segment fully outside the frame: skip the copy.
                return
            }
            let projectedDrawOrder = modelEntity.drawOrder == Int.max
                ? Int.max
                : modelEntity.drawOrder + 1
            projected.append(CADEntity(
                layerID: modelEntity.layerID,
                blockID: modelEntity.blockID,
                localGeometry: geometry,
                dimensionMetadata: modelEntity.dimensionMetadata,
                leaderData: modelEntity.leaderData,
                arrayData: modelEntity.arrayData,
                transform: projection.multiplying(by: modelEntity.transform),
                xdata: xdata,
                drawOrder: projectedDrawOrder,
                localBoundingBox: bbox,
                anchorPoints: modelEntity.anchorPoints))
        }
        for viewport in cache.exactViewports where viewport.isUsable && !viewport.isSystemViewport {
            let projection = viewport.modelToPaperTransform
            for modelEntity in modelEntities
            where viewport.intersects(modelEntity)
                || (modelEntity.blockID.map { xrefBlockIDs.contains($0) } ?? false) {
                appendProjected(
                    modelEntity, projection: projection,
                    xdata: viewport.projectedXData(modelEntity.xdata),
                    viewport: viewport)
            }
        }
        if cache.exactViewports.isEmpty, let projection = cache.syntheticProjection {
            let projectionString = viewportProjectionString(projection)
            for modelEntity in modelEntities {
                appendProjected(
                    modelEntity, projection: projection,
                    xdata: syntheticViewportXData(modelEntity.xdata, projectionString: projectionString))
            }
        }
        return projected
    }


    /// Trim one projected model-space line to its viewport's paper frame.
    /// Liang-Barsky clip in paper coordinates (correct under twist), then
    /// back-mapped to model-local geometry. Returns nil when the segment
    /// lies fully outside the frame; returns the input unchanged when the
    /// segment is fully inside.
    private static func trimmedLine(
        start: Vector3, end: Vector3,
        modelTransform: Transform3D, projection: Transform3D,
        viewport: SheetViewport
    ) -> (Vector3, Vector3)? {
        let fullMap = projection.multiplying(by: modelTransform)
        let a = fullMap.transformPoint(start)
        let b = fullMap.transformPoint(end)
        let rect = viewport.paperRect
        func inside(_ p: Vector3) -> Bool {
            p.x >= rect.minX && p.x <= rect.maxX
                && p.y >= rect.minY && p.y <= rect.maxY
        }
        if inside(a), inside(b) { return (start, end) }
        var t0 = 0.0
        var t1 = 1.0
        let dx = b.x - a.x
        let dy = b.y - a.y
        func clip(_ p: Double, _ q: Double) -> Bool {
            if p == 0 { return q >= 0 }
            let r = q / p
            if p < 0 {
                if r > t1 { return false }
                if r > t0 { t0 = r }
            } else {
                if r < t0 { return false }
                if r < t1 { t1 = r }
            }
            return true
        }
        guard clip(-dx, a.x - rect.minX), clip(dx, rect.maxX - a.x),
              clip(-dy, a.y - rect.minY), clip(dy, rect.maxY - a.y) else { return nil }
        guard t1 >= t0 else { return nil }
        let ca = Vector3(x: a.x + dx * t0, y: a.y + dy * t0, z: a.z + (b.z - a.z) * t0)
        let cb = Vector3(x: a.x + dx * t1, y: a.y + dy * t1, z: a.z + (b.z - a.z) * t1)
        let inv = fullMap.inverse()
        return (inv.transformPoint(ca), inv.transformPoint(cb))
    }

    public static func importDXF(filePath: String) throws -> (layers: [Layer], blocks: [CADBlock], entities: [CADEntity], textStyleFonts: [String: String], linetypePatterns: [String: [Double]], dimensionStyles: [String: CADDimensionStyle]) {
        let result = try importDXFViews(filePath: filePath)
        return (result.layers, result.blocks, result.entities, result.textStyleFonts, result.linetypePatterns, result.dimensionStyles)
    }

    public static func importDXFViews(filePath: String) throws -> DXFImportResult {
        let reader = DXFReader()
        _ = try reader.readFile(at: filePath)
        return convertDXFToCAD(reader: reader)
    }

    private static func convertDXFToCAD(reader: DXFReader) -> DXFImportResult {
        DXFProfile.reset("convertDXFToCAD")
        let entityCount = reader.entities.count
        let blockCount = reader.blocks.count
        let totalBlockEntities = reader.blocks.reduce(0) { $0 + $1.entities.count }
        print("[DXFImporter] Converting: \(entityCount) entities, \(blockCount) blocks (\(totalBlockEntities) sub-entities), \(reader.layers.count) layers")

        // REGION bodies are opaque ACIS payloads. Bodies WITH modeler data
        // are retained verbatim for byte-faithful export (not editable);
        // only bodies with neither ACIS data nor boundary loops are
        // dropped. Count the dropped ones here so the loss is visible
        // instead of silent (Step 5).
        func isDroppedRegion(_ e: DXFEntity) -> Bool {
            guard let region = e as? DXFRegionEntity else { return false }
            return region.acisLines.isEmpty
                && region.boundaryLoops.allSatisfy(\.isEmpty)
        }
        func isPreservedRegion(_ e: DXFEntity) -> Bool {
            guard let region = e as? DXFRegionEntity else { return false }
            return !region.acisLines.isEmpty
        }
        let regionCount = reader.entities.filter(isDroppedRegion).count
            + reader.blocks.reduce(0) { $0 + $1.entities.filter(isDroppedRegion).count }
        if regionCount > 0 {
            print("[DXFImporter] WARNING: skipped \(regionCount) REGION entit\(regionCount == 1 ? "y" : "ies"): no ACIS data or boundary loops; redraw or BOUNDARY the outline to recover the loop.")
        }
        let preservedCount = reader.entities.filter(isPreservedRegion).count
            + reader.blocks.reduce(0) { $0 + $1.entities.filter(isPreservedRegion).count }
        if preservedCount > 0 {
            print("[DXFImporter] Preserved \(preservedCount) REGION ACIS bod\(preservedCount == 1 ? "y" : "ies") (opaque, not editable).")
        }

        // Referenced-media definitions (IMAGEDEF / PDFDEFINITION).
        // Built before entity conversion so image instances can be
        // retargeted from saved paths to definition names.
        var mediaNamesUsed = Set<String>()
        func uniqueMediaName(_ base: String) -> String {
            let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
            let stem = trimmed.isEmpty ? "Reference" : trimmed
            var candidate = stem
            var suffix = 1
            while !mediaNamesUsed.insert(candidate.uppercased()).inserted {
                suffix += 1
                candidate = "\(stem)_\(suffix)"
            }
            return candidate
        }
        func mediaStem(_ path: String) -> String {
            let component = path.replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/").last.map(String.init) ?? path
            return (component as NSString).deletingPathExtension
        }
        var imageDefinitions: [CADImageDefinition] = []
        var imageDefNameByHandle: [UInt32: String] = [:]
        for def in reader.imagedefs where !def.name_p.isEmpty {
            let base = reader.objectDictionaryNameByHandle[def.handle]
                .flatMap { $0.isEmpty ? nil : $0 } ?? mediaStem(def.name_p)
            let name = uniqueMediaName(base)
            imageDefinitions.append(CADImageDefinition(
                name: name, savedPath: def.name_p,
                pixelWidth: Int(def.u.rounded()), pixelHeight: Int(def.v.rounded())))
            if def.handle != 0 { imageDefNameByHandle[def.handle] = name }
        }
        var pdfDefinitions: [CADPdfDefinition] = []
        var pdfDefNameByHandle: [UInt32: String] = [:]
        for (handle, def) in reader.pdfDefinitions.sorted(by: { $0.key < $1.key })
        where !def.filename.isEmpty {
            let base = reader.objectDictionaryNameByHandle[handle]
                .flatMap { $0.isEmpty ? nil : $0 } ?? mediaStem(def.filename)
            let name = uniqueMediaName(base)
            pdfDefinitions.append(CADPdfDefinition(
                name: name, savedPath: def.filename,
                pageNumber: Int(def.pageName) ?? 1))
            pdfDefNameByHandle[handle] = name
        }
        // Retarget instances to definition names before conversion.
        func retargetMedia(_ list: [DXFEntity]) {
            for entity in list {
                if let image = entity as? DXFImageEntity,
                   let name = imageDefNameByHandle[image.ref] {
                    image.imageFilePath = name
                }
                if let underlay = entity as? DXFUnderlayEntity,
                   let name = pdfDefNameByHandle[underlay.ref] {
                    underlay.definitionName = name
                }
                if let block = entity as? DXFBlockEntity { retargetMedia(block.entities) }
            }
        }
        retargetMedia(reader.entities)
        for block in reader.blocks { retargetMedia(block.entities) }

        // Guard against pathological data
        guard entityCount < 10_000_000 else {
            print("[DXFImporter] ERROR: \(entityCount) entities exceeds safety limit")
            return DXFImportResult(layers: [], blocks: [], entities: [], textStyles: ["Standard": .standard], linetypePatterns: [:], dimensionStyles: [:], leaderStyles: ["Standard": .standard], views: [])
        }

        let globalLineTypeScale = reader.header.ltScale > 0 ? reader.header.ltScale : 1.0
        let pointDisplayMode: Int = {
            if let value = reader.header.headerVars["$PDMODE"] as? Int { return value }
            if let value = reader.header.headerVars["$PDMODE"] as? Int32 { return Int(value) }
            return 0
        }()
        let renderPointEntities = pointDisplayMode != 1
        var layers: [Layer] = []
        var layerNameToID: [String: UUID] = [:]

        for table in reader.layers {
            let handle = UUID()
            let name = table.name.isEmpty ? "0" : table.name
            layerNameToID[name.uppercased()] = handle
            let color = DXFColorTable.aciToRGBA(table.color, color24: table.color24)
            let absTableColor = Int(abs(table.color))
            let tableColorSource: LayerColorSource
            if !table.colorBookName.isEmpty {
                tableColorSource = .colorBook(name: table.colorBookName)
            } else if table.color24 >= 0 {
                tableColorSource = .trueColor
            } else if (1...255).contains(absTableColor) {
                tableColorSource = .aci(absTableColor)
            } else if DXFColorTable.isACI(color) {
                tableColorSource = .aci(Int(DXFColorTable.rgbaToACI(color)))
            } else {
                tableColorSource = .trueColor
            }
            let layer = Layer(handle: handle,
                              name: name,
                              isVisible: (table.color >= 0),
                              isFrozen: (table.flags & 1) != 0,
                              freezeInNewViewports: (table.flags & 2) != 0,
                              isLocked: (table.flags & 4) != 0,
                              layerDescription: table.layerDescription,
                              isReconciled: table.isReconciled,
                              transparency: DXFColorTable.transparencyPercent(table.transparency),
                              lineWeight: DXFColorTable.lineWeightToMM(Double(table.lWeight.dxfInt)),
                              color: color,
                              colorSource: tableColorSource,
                              lineType: table.lineType.isEmpty ? "CONTINUOUS" : table.lineType,
                              isPlottable: table.plotFlag,
                              plotStyleHandle: table.plotStyleHandle == 0
                                  ? nil
                                  : String(table.plotStyleHandle, radix: 16).uppercased(),
                              plotStyleName: Self.plotStyleName(
                                  xdataName: table.plotStyleName,
                                  handle: table.plotStyleHandle,
                                  dictionaryNameByHandle: reader.objectDictionaryNameByHandle))
            layers.append(layer)
        }
        if layerNameToID["0"] == nil {
            let handle = UUID()
            layerNameToID["0"] = handle
            let layer = Layer(handle: handle, name: "0", isVisible: true, lineWeight: 0.25, color: .white)
            layers.append(layer)
        }

        func layerID(for entity: DXFEntity) -> UUID {
            let name = entity.layer.isEmpty ? "0" : entity.layer
            return layerNameToID[name.uppercased()] ?? layerNameToID["0"]!
        }

        var sourceEntityByHandle: [UInt32: DXFEntity] = [:]
        for entity in reader.entities where entity.handle != 0 {
            sourceEntityByHandle[entity.handle] = entity
        }
        for block in reader.blocks {
            for entity in block.entities where entity.handle != 0 {
                sourceEntityByHandle[entity.handle] = entity
            }
        }
        resolveAssociativeHatchBoundaries(
            in: reader.entities,
            sourceEntityByHandle: sourceEntityByHandle)
        resolveRegionBoundaries(
            in: reader.entities,
            sourceEntityByHandle: sourceEntityByHandle)
        for block in reader.blocks {
            resolveAssociativeHatchBoundaries(
                in: block.entities,
                sourceEntityByHandle: sourceEntityByHandle)
            resolveRegionBoundaries(
                in: block.entities,
                sourceEntityByHandle: sourceEntityByHandle)
        }


        var blockByName: [String: DXFBlockEntity] = [:]
        for block in reader.blocks where !block.name.isEmpty { blockByName[block.name] = block }
        var blockNameToID: [String: UUID] = [:]
        var blockBaseByName: [String: Vector3] = [:]
        for block in reader.blocks where !block.name.isEmpty {
            blockNameToID[block.name] = UUID()
            blockBaseByName[block.name] = Self.cadPoint(block.basePoint)
        }

        var blockNameByHandle: [UInt32: String] = [:]
        var blockHandleByName: [String: UInt32] = [:]
        for record in reader.blockRecords where record.handle != 0 && !record.name.isEmpty {
            blockNameByHandle[record.handle] = record.name
            blockHandleByName[record.name.uppercased()] = record.handle
        }
        for block in reader.blocks where block.parentHandle != 0 && !block.name.isEmpty {
            blockNameByHandle[block.parentHandle] = block.name
            blockHandleByName[block.name.uppercased()] = block.parentHandle
        }
        var blockAttributeDefinitionByHandle: [UInt32: DXFTextEntity] = [:]
        for block in reader.blocks {
            for entity in block.entities {
                guard let attribute = entity as? DXFTextEntity,
                      attribute.eType == .aTTDEF,
                      attribute.handle != 0 else { continue }
                blockAttributeDefinitionByHandle[attribute.handle] = attribute
            }
        }
        var textStyleNameByHandle: [UInt32: String] = [:]
        for textStyle in reader.textstyles where textStyle.handle != 0 && !textStyle.name.isEmpty {
            textStyleNameByHandle[textStyle.handle] = textStyle.name
        }
        let dimensionStyles = Self.convertDimensionStyles(
            reader.dimstyles,
            blockNameByHandle: blockNameByHandle,
            textStyleNameByHandle: textStyleNameByHandle)
        var leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard]
        var leaderStyleByHandle: [UInt32: CADLeaderStyle] = [:]
        for entry in reader.mleaderStyles {
            let pathType: CADLeaderPathType = entry.pathType == 2
                ? .spline
                : (entry.pathType == 0 ? .none : .straight)
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = name.isEmpty ? "Standard" : name
            let arrowBlockName = entry.arrowheadHandle == 0
                ? nil
                : blockNameByHandle[entry.arrowheadHandle]
            let arrowhead = Self.leaderArrowhead(blockName: arrowBlockName)
            let style = CADLeaderStyle(
                name: resolvedName,
                pathType: pathType,
                arrowEnabled: entry.arrowSize > 0 && arrowhead != .none,
                arrowSize: max(entry.arrowSize, 0),
                arrowhead: arrowhead,
                arrowBlockName: arrowhead == .custom ? arrowBlockName : nil,
                landingEnabled: entry.landingEnabled,
                doglegEnabled: entry.doglegEnabled,
                doglegLength: max(entry.doglegLength, 0),
                contentGap: max(entry.landingGap, 0),
                textHeight: max(entry.textHeight, 0.0001),
                textStyleName: textStyleNameByHandle[entry.textStyleHandle] ?? "Standard",
                textFrameEnabled: entry.textFrameEnabled,
                textAlignment: Self.leaderTextAlignment(entry.textAlignment),
                textAngleType: Self.leaderTextAngleType(entry.textAngleType),
                textAttachmentDirection: Self.leaderAttachmentDirection(entry.attachmentDirection),
                leftAttachment: Self.leaderTextAttachment(entry.leftAttachment),
                rightAttachment: Self.leaderTextAttachment(entry.rightAttachment),
                topAttachment: Self.leaderTextAttachment(entry.topAttachment),
                bottomAttachment: Self.leaderTextAttachment(entry.bottomAttachment),
                alwaysLeftJustify: entry.alwaysLeftJustify,
                maxLeaderPoints: entry.maxLeaderPoints,
                blockScale: max(entry.blockScale, 0.0001),
                blockRotation: entry.blockRotation)
            leaderStyles[resolvedName] = style
            if entry.handle != 0 { leaderStyleByHandle[entry.handle] = style }
        }
        var mlineStyles: [String: CADMlineStyle] = ["Standard": .standard]
        for entry in reader.mlineStyles {
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = name.isEmpty ? "Standard" : name
            mlineStyles[resolvedName] = CADMlineStyle(
                name: resolvedName,
                description: entry.desc,
                elements: entry.elements.map {
                    CADMlineElement(
                        offset: $0.offset, colorACI: $0.color,
                        linetype: $0.lineType)
                },
                fillEnabled: (entry.flags & 1) != 0,
                fillColorACI: entry.fillColor,
                startAngle: entry.startAngle,
                endAngle: entry.endAngle)
        }

        // Text styles must precede block geometry conversion: block
        // bounding boxes measure SHX text with the resolved style faces.
        var textStyles: [String: CADTextStyle] = ["Standard": .standard]
        for entry in reader.textstyles where !entry.name.isEmpty {
            let style = CADTextStyle(
                name: entry.name,
                fontFile: entry.font.isEmpty ? "simplex.shx" : entry.font,
                bigFontFile: entry.bigFont,
                fixedHeight: entry.height,
                widthFactor: entry.width == 0 ? 1 : entry.width,
                obliqueAngle: entry.oblique,
                isAnnotative: false
            ).normalized
            textStyles[style.name] = style
        }
        let textStyleFonts = Dictionary(
            textStyles.values.map { ($0.name, $0.fontFile) },
            uniquingKeysWith: { first, _ in first })

        DXFProfile.mark("setup: layers/styles/leader/handle maps")
        var dimensionBlockNamesUpper: Set<String> = []
        for entity in reader.entities {
            if let dim = entity as? DXFDimensionEntity, !dim.name.isEmpty {
                dimensionBlockNamesUpper.insert(dim.name.uppercased())
            }
        }
        for block in reader.blocks {
            for entity in block.entities {
                if let dim = entity as? DXFDimensionEntity, !dim.name.isEmpty {
                    dimensionBlockNamesUpper.insert(dim.name.uppercased())
                }
            }
        }

        func resolveLegacyLeaderStyleInfo(for leader: DXFLeaderEntity) -> (
            styleName: String,
            dimensionStyle: CADDimensionStyle,
            leaderScale: Double,
            effectiveArrowSize: Double,
            effectiveTextOffset: Double,
            arrowBlockName: String?,
            arrowhead: CADLeaderArrowhead,
            dimClrd: Int?,
            dimClrdColor: ColorRGBA?
        ) {
            let styleName = leader.style.isEmpty ? "Standard" : leader.style
            let sourceDimensionStyle = reader.dimstyles.first {
                $0.name.caseInsensitiveCompare(styleName) == .orderedSame
            }
            let dimensionStyle = dimensionStyles[styleName]
                ?? dimensionStyles.first {
                    $0.key.caseInsensitiveCompare(styleName) == .orderedSame
                }?.value
                ?? .default
            let dstyle = Self.legacyLeaderDStyleOverrides(leader)
            // DIMSTYLE stores raw DIMASZ/DIMGAP with DIMSCALE kept separate:
            // fold it in here, honoring a per-leader DSTYLE DIMSCALE (40)
            // override. Mirrors CADDimensionStyle.scaled() used by dimensions.
            let leaderDimScale = dstyle.dimScale ?? dimensionStyle.overallScale
            let leaderScale = leaderDimScale == 0 ? 1.0 : abs(leaderDimScale)
            let effectiveArrowSize = max(
                (dstyle.arrowSize ?? dimensionStyle.arrowSize) * leaderScale,
                0)
            let effectiveTextOffset = max(
                (dstyle.textOffset ?? dimensionStyle.textOffset) * leaderScale,
                0)
            let arrowBlockName: String?
            if let handleOverride = dstyle.dimLdrBlkHandle {
                arrowBlockName = handleOverride == 0 ? nil : blockNameByHandle[handleOverride]
            } else if let nameOverride = dstyle.dimLdrBlk {
                arrowBlockName = nameOverride.isEmpty ? nil : nameOverride
            } else if let blkHandleOverride = dstyle.dimBlkHandle {
                arrowBlockName = blkHandleOverride == 0 ? nil : blockNameByHandle[blkHandleOverride]
            } else if let blkNameOverride = dstyle.dimBlk {
                arrowBlockName = blkNameOverride.isEmpty ? nil : blkNameOverride
            } else {
                arrowBlockName = sourceDimensionStyle.flatMap { source -> String? in
                    if source.dimldrblkHandle != 0,
                       let name = blockNameByHandle[source.dimldrblkHandle] {
                        return name
                    }
                    if !source.dimldrblk.isEmpty { return source.dimldrblk }
                    if source.dimblkHandle != 0,
                       let name = blockNameByHandle[source.dimblkHandle] {
                        return name
                    }
                    return source.dimblk.isEmpty ? nil : source.dimblk
                }
            }
            let arrowhead = Self.leaderArrowhead(blockName: arrowBlockName)
            let rawDimClrd = dstyle.dimClrd ?? sourceDimensionStyle?.dimclrd ?? 0
            let dimClrdColor: ColorRGBA? = (1...255).contains(rawDimClrd)
                ? DXFColorTable.aciToRGBA(Int32(rawDimClrd), color24: -1)
                : nil
            return (
                styleName: styleName,
                dimensionStyle: dimensionStyle,
                leaderScale: leaderScale,
                effectiveArrowSize: effectiveArrowSize,
                effectiveTextOffset: effectiveTextOffset,
                arrowBlockName: arrowBlockName,
                arrowhead: arrowhead,
                dimClrd: dimClrdColor != nil ? rawDimClrd : nil,
                dimClrdColor: dimClrdColor)
        }

        func legacyLeaderHookDirection(
            for leader: DXFLeaderEntity,
            branchVertices: [Vector3],
            contentPosition: Vector3
        ) -> Vector3? {
            guard leader.hookFlag != 0, branchVertices.count >= 2 else { return nil }
            let last = branchVertices[branchVertices.count - 1]
            let previous = branchVertices[branchVertices.count - 2]
            let segmentDirection = (last - previous).normalized
            if segmentDirection.magnitudeSquared > 1e-18 {
                return segmentDirection
            }
            var horizontal = Vector3(
                x: leader.horizDir.x,
                y: -leader.horizDir.y,
                z: leader.horizDir.z).normalized
            if horizontal.magnitudeSquared <= 1e-18 {
                horizontal = Vector3(
                    x: contentPosition.x >= last.x ? 1 : -1,
                    y: 0,
                    z: 0)
            } else if leader.hookLine == 0 {
                horizontal = horizontal * -1
            }
            return horizontal
        }

        var blockGeometryCache: [String: [StyledPrimitive]] = [:]

        func convertBlockGeometry(named name: String, visited: Set<String> = []) -> [StyledPrimitive] {
            if let cached = blockGeometryCache[name] { return cached }
            guard let block = blockByName[name], !visited.contains(name) else { return [] }

            var nextVisited = visited
            nextVisited.insert(name)
            var geometry: [StyledPrimitive] = []
            let upperBlockName = name.uppercased()
            let isDimensionBlock = upperBlockName.hasPrefix("*D") || dimensionBlockNamesUpper.contains(upperBlockName)

            for entity in block.entities {
                guard Self.shouldRenderAttributeEntity(entity) else { continue }
                let isDimensionDefpoint = isDimensionBlock
                    && entity.eType == .pOINT
                    && LayerAccess.isDefpointsLayerName(entity.layer)
                if entity.eType == .pOINT && !renderPointEntities && !isDimensionDefpoint { continue }

                if let insert = entity as? DXFInsertEntity, blockByName[insert.name] != nil {
                    let child = convertBlockGeometry(named: insert.name, visited: nextVisited)
                    guard !child.isEmpty else { continue }
                    let columns = max(1, insert.colCount)
                    let rows = max(1, insert.rowCount)
                    for row in 0..<rows {
                        for column in 0..<columns {
                            let transform = Self.insertTransform(insert, column: column, row: row)
                            geometry.append(contentsOf: Self.transformStyledPrimitives(
                                child,
                                by: transform,
                                nestedInsertStyle: Self.primitiveStyle(from: insert)))
                        }
                    }
                    for attribute in insert.attributes
                        where Self.shouldRenderAttributeEntity(attribute) {
                        let __pt583 = DXFProfile.tic()
                        let values = DXFEntityConverter.convertEntityToPrimitives(
                            attribute,
                            bylayerColor: nil).map {
                                StyledPrimitive(
                                    primitive: $0,
                                    style: Self.primitiveStyle(from: attribute),
                                    xdata: Self.entityStyleXData(
                                        from: attribute,
                                        globalLineTypeScale: globalLineTypeScale))
                            }
                        DXFProfile.toc(__pt583, "  -> convertEntityToPrimitives")
                        geometry.append(contentsOf: Self.transformStyledPrimitives(
                            values,
                            by: .identity,
                            nestedInsertStyle: Self.primitiveStyle(from: insert)))
                    }
                    continue
                }

                if let dimension = entity as? DXFDimensionEntity,
                   blockByName[dimension.name] != nil {
                    // Cached geometry below is pre-rebased; dimension references were
                    // historically baked verbatim (with optional 12/22/32 clonePoint
                    // offset), so apply `childBase + cloneOffset` before checking
                    // whether the `*D` content is genuinely stale.
                    let childGeometry = convertBlockGeometry(named: dimension.name, visited: nextVisited)
                    let childBase = blockBaseByName[dimension.name] ?? .zero
                    let totalShift = childBase + Self.dimensionCloneOffset(for: dimension)
                    let placed: [StyledPrimitive]
                    if abs(totalShift.x) <= 1e-12
                        && abs(totalShift.y) <= 1e-12
                        && abs(totalShift.z) <= 1e-12 {
                        placed = childGeometry
                    } else {
                        let shiftTransform = Transform3D.translated(by: totalShift)
                        placed = childGeometry.map {
                            StyledPrimitive(
                                primitive: Self.transformPrimitive($0.primitive, by: shiftTransform),
                                style: $0.style,
                                xdata: Self.transformedPrimitiveXData($0.xdata, by: shiftTransform))
                        }
                    }
                    // Associative dimensions regenerate their anonymous display
                    // block on load; stale stored content (e.g. absolute WCS
                    // coordinates for a dimension nested in a block definition)
                    // would double-transform at every INSERT and explode zoom
                    // extents, so rebuild it from the definition points.
                    // Healthy content overlaps those points and bakes verbatim.
                    if let repaired = Self.regeneratedStaleNestedDimension(
                        dimension,
                        placed: placed,
                        dimensionStyles: dimensionStyles,
                        globalLineTypeScale: globalLineTypeScale) {
                        geometry.append(contentsOf: repaired)
                    } else {
                        geometry.append(contentsOf: placed)
                    }
                    continue
                }

                if let leader = entity as? DXFLeaderEntity, leader.vertices.count >= 2 {
                    let info = resolveLegacyLeaderStyleInfo(for: leader)
                    let branchVertices = leader.vertices.map {
                        Vector3(x: $0.x, y: -$0.y, z: $0.z)
                    }
                    let contentPosition = branchVertices.last ?? .zero
                    let hookDirection = legacyLeaderHookDirection(
                        for: leader,
                        branchVertices: branchVertices,
                        contentPosition: contentPosition)
                    let hookLength = hookDirection == nil
                        ? 0
                        : max(leader.textWidth + info.effectiveTextOffset, 0)
                    let leaderStyleConfig = CADLeaderStyle(
                        name: info.styleName,
                        pathType: leader.leaderType == 1 ? .spline : .straight,
                        arrowEnabled: leader.arrow != 0
                            && info.effectiveArrowSize > 1e-9
                            && info.arrowhead != .none,
                        arrowSize: info.effectiveArrowSize,
                        arrowhead: info.arrowhead,
                        arrowBlockName: info.arrowhead == .custom ? info.arrowBlockName : nil,
                        landingEnabled: hookLength > 1e-9,
                        doglegEnabled: hookLength > 1e-9,
                        doglegLength: hookLength,
                        contentGap: info.effectiveTextOffset,
                        textHeight: max(info.dimensionStyle.textHeight * info.leaderScale, 0.0001),
                        textStyleName: info.dimensionStyle.textStyle ?? "Standard")
                    // Content inside a block definition (MTEXT/TEXT) is converted
                    // as its own sibling entity, so keep contentType = .none here
                    // to avoid duplicating text while preserving leader stroke/arrow.
                    let leaderData = CADLeaderData(
                        styleName: leaderStyleConfig.name,
                        branches: [CADLeaderBranch(
                            vertices: branchVertices,
                            doglegDirection: hookDirection,
                            doglegLength: hookLength > 1e-9 ? hookLength : nil)],
                        contentType: .none,
                        text: "",
                        contentPosition: contentPosition,
                        isLegacyLeader: true,
                        styleOverrides: leaderStyleConfig)
                    let resolvedGeometry = CADLeaderGeometry.build(
                        data: leaderData,
                        style: leaderStyleConfig,
                        blockResolver: { targetName in
                            let matchName = blockByName.keys.first {
                                $0.caseInsensitiveCompare(targetName) == .orderedSame
                            } ?? blockByName.keys.first {
                                Self.normalizedLeaderBlockKey($0) == Self.normalizedLeaderBlockKey(targetName)
                            }
                            guard let matchName, !nextVisited.contains(matchName) else { return nil }
                            let child = convertBlockGeometry(named: matchName, visited: nextVisited)
                            return CADBlock(name: matchName, geometry: child.map(\.primitive))
                        })
                    var primStyle = Self.primitiveStyle(from: leader)
                    var primXData = Self.entityStyleXData(
                        from: leader,
                        globalLineTypeScale: globalLineTypeScale)
                    if let clrdColor = info.dimClrdColor, let clrdIndex = info.dimClrd {
                        primStyle.color = clrdColor
                        primStyle.isColorByBlock = false
                        primXData["dxf.color"] = .string(String(
                            format: "#%02X%02X%02X", clrdColor.r, clrdColor.g, clrdColor.b))
                        primXData["dxf.colorIndex"] = .int(clrdIndex)
                    }
                    for prim in resolvedGeometry {
                        let recolored = info.dimClrdColor.map {
                            Self.withReplacedPrimitiveColor(prim, $0)
                        } ?? prim
                        geometry.append(StyledPrimitive(
                            primitive: recolored,
                            style: primStyle,
                            xdata: primXData))
                    }
                    continue
                }

                let style = Self.primitiveStyle(from: entity)
                var xdata = Self.entityStyleXData(
                    from: entity,
                    globalLineTypeScale: globalLineTypeScale)
                if isDimensionDefpoint {
                    xdata["dxf.dimensionDefpoint"] = .int(1)
                }
                let __pt611 = DXFProfile.tic()
                let primitives = DXFEntityConverter.convertEntityToPrimitives(
                    entity,
                    bylayerColor: nil,
                    showAttributeDefinitionTagWhenEmpty: entity.eType == .aTTDEF)
                DXFProfile.toc(__pt611, "  -> convertEntityToPrimitives")
                geometry.append(contentsOf: primitives.map {
                    StyledPrimitive(primitive: $0, style: style, xdata: xdata)
                })
            }

            // Rebase-at-import: store every definition (0,0)-based so INSERT
            // transforms need no base compensation. Nested inserts above already
            // baked with the base-free transform; shift the assembled own-frame
            // geometry by -ownBase. Hatch pattern caches follow the standard
            // transform rule (stripped; regenerated downstream from geometry).
            let ownBase = blockBaseByName[name] ?? .zero
            if ownBase.x != 0 || ownBase.y != 0 || ownBase.z != 0 {
                let rebase = Transform3D.translated(by: Vector3(x: -ownBase.x, y: -ownBase.y, z: -ownBase.z))
                geometry = geometry.map {
                    StyledPrimitive(primitive: Self.transformPrimitive($0.primitive, by: rebase), style: $0.style, xdata: Self.transformedPrimitiveXData($0.xdata, by: rebase))
                }
            }

            blockGeometryCache[name] = geometry
            return geometry
        }

        var blocks: [CADBlock] = []
        var blockByID: [UUID: CADBlock] = [:]
        var pendingXrefs: [DXFPendingXref] = []
        for block in reader.blocks {
            guard let handle = blockNameToID[block.name] else { continue }
            // External reference: definition only — geometry comes from
            // the referenced file via the XrefLoader, never baked here.
            if let descriptor = CADXrefDescriptor(dxfFlags: block.flags, xrefPath: block.xrefPath) {
                let cadBlock = CADBlock(
                    handle: handle,
                    name: block.name,
                    geometry: [],
                    dxfFlags: block.flags,
                    xrefDescriptor: descriptor)
                blocks.append(cadBlock)
                blockByID[handle] = cadBlock
                pendingXrefs.append(DXFPendingXref(
                    blockHandle: handle, blockName: block.name,
                    savedPath: descriptor.savedPath, isOverlay: descriptor.isOverlay))
                continue
            }
            let styledGeometry = convertBlockGeometry(named: block.name)
            let cadBlock = CADBlock(
                handle: handle,
                name: block.name,
                geometry: styledGeometry.map(\.primitive),
                primitiveStyles: Dictionary(uniqueKeysWithValues:
                    styledGeometry.enumerated().compactMap { index, item in
                        guard let style = item.style else { return nil }
                        return (index, style)
                    }),
                primitiveXData: Dictionary(uniqueKeysWithValues:
                    styledGeometry.enumerated().compactMap { index, item in
                        guard !item.xdata.isEmpty else { return nil }
                        return (index, item.xdata)
                    }),
                dxfFlags: block.flags,
                isInternalTableDisplayBlock: block.name.hasPrefix("*T"),
                attributeDefinitions: Self.attributeDefinitions(in: block, base: blockBaseByName[block.name] ?? .zero),
                textContext: CADTextBoundsContext(
                    textStyleFonts: textStyleFonts,
                    textStyles: textStyles,
                    xdataByIndex: Dictionary(
                        uniqueKeysWithValues: styledGeometry.enumerated().map {
                            ($0.offset, $0.element.xdata)
                        })))
            blocks.append(cadBlock)
            blockByID[handle] = cadBlock
        }

        let leaderBlockByKey = Dictionary(
            blocks.map { (Self.normalizedLeaderBlockKey($0.name), $0) },
            uniquingKeysWith: { first, _ in first })

        func resolveLeaderBlock(named name: String) -> CADBlock? {
            if let exact = blocks.first(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) {
                return exact
            }
            return leaderBlockByKey[Self.normalizedLeaderBlockKey(name)]
        }

        DXFProfile.mark("block geometry conversion")
        let sortEntsFlags: Int = {
            if let value = reader.header.headerVars["$SORTENTS"] as? Int { return value }
            if let value = reader.header.headerVars["$SORTENTS"] as? Int32 { return Int(value) }
            return 127
        }()
        let sortEntsRegenEnabled = (sortEntsFlags & 16) != 0

        func drawOrderedEntities(
            _ sourceEntities: [DXFEntity],
            ownerHandle preferredOwnerHandle: UInt32
        ) -> [DXFEntity] {
            guard sortEntsRegenEnabled, sourceEntities.count > 1 else {
                return sourceEntities
            }

            let ownerHandle: UInt32 = {
                if preferredOwnerHandle != 0 { return preferredOwnerHandle }
                var counts: [UInt32: Int] = [:]
                for entity in sourceEntities where entity.parentHandle != 0 {
                    counts[entity.parentHandle, default: 0] += 1
                }
                return counts.max { lhs, rhs in lhs.value < rhs.value }?.key ?? 0
            }()
            guard ownerHandle != 0 else { return sourceEntities }

            var sortHandlesByEntity: [UInt32: UInt32] = [:]
            for table in reader.sortEntsTables where table.ownerHandle == ownerHandle {
                sortHandlesByEntity.merge(
                    table.sortHandlesByEntity,
                    uniquingKeysWith: { _, replacement in replacement })
            }
            guard !sortHandlesByEntity.isEmpty else { return sourceEntities }

            return sourceEntities.enumerated().sorted { lhs, rhs in
                let lhsHandle = lhs.element.handle
                let rhsHandle = rhs.element.handle
                let lhsSortHandle: UInt32?
                if let mapped = sortHandlesByEntity[lhsHandle] {
                    lhsSortHandle = mapped
                } else {
                    lhsSortHandle = lhsHandle == 0 ? nil : lhsHandle
                }
                let rhsSortHandle: UInt32?
                if let mapped = sortHandlesByEntity[rhsHandle] {
                    rhsSortHandle = mapped
                } else {
                    rhsSortHandle = rhsHandle == 0 ? nil : rhsHandle
                }
                let lhsKey = lhsSortHandle.map(UInt64.init) ?? UInt64.max
                let rhsKey = rhsSortHandle.map(UInt64.init) ?? UInt64.max
                if lhsKey != rhsKey { return lhsKey < rhsKey }
                return lhs.offset < rhs.offset
            }.map { $0.element }
        }

        func convertEntities(
            _ sourceEntities: [DXFEntity],
            ownerHandle: UInt32 = 0
        ) -> [CADEntity] {
            DXFProfile.mark("  convertEntities: entry (idle before)")
            let orderedEntities = drawOrderedEntities(
                sourceEntities,
                ownerHandle: ownerHandle)
            var converted: [CADEntity] = []
            converted.reserveCapacity(orderedEntities.count)
            var seenArrayGroups = Set<UUID>()
            let attachedLeaderAnnotations = Set(orderedEntities.compactMap { entity -> UInt32? in
                guard let leader = entity as? DXFLeaderEntity, leader.annotHandle != 0 else { return nil }
                return leader.annotHandle
            })

            for (drawOrder, entity) in orderedEntities.enumerated() {
                guard Self.shouldRenderAttributeEntity(entity) else { continue }
                if entity.eType == .pOINT && !renderPointEntities { continue }
                if attachedLeaderAnnotations.contains(entity.handle) { continue }

                if let leader = entity as? DXFLeaderEntity, leader.vertices.count >= 2 {
                    let associated = leader.annotHandle == 0 ? nil : reader.entities.first { $0.handle == leader.annotHandle }
                    let textEntity = associated as? DXFTextEntity
                    let mtextEntity = textEntity as? DXFMTextEntity
                    let insertEntity = associated as? DXFInsertEntity
                    let leaderInfo = resolveLegacyLeaderStyleInfo(for: leader)
                    let contentPosition = textEntity.map { Vector3(x: $0.basePoint.x, y: -$0.basePoint.y, z: $0.basePoint.z) }
                        ?? insertEntity.map { Vector3(x: $0.basePoint.x, y: -$0.basePoint.y, z: $0.basePoint.z) }
                        ?? leader.vertices.last.map { Vector3(x: $0.x, y: -$0.y, z: $0.z) }
                        ?? .zero
                    let textAttachmentPoint: Int? = {
                        if let mtextEntity, (1...9).contains(mtextEntity.textGen) {
                            return mtextEntity.textGen
                        }
                        guard let textEntity else { return nil }
                        let horizontal = min(max(textEntity.alignH, 0), 2) + 1
                        switch textEntity.alignV {
                        case 3: return horizontal
                        case 2: return horizontal + 3
                        case 1: return horizontal + 6
                        default: return nil
                        }
                    }()
                    let textWidth = mtextEntity.flatMap {
                        $0.widthScale > 1e-9 ? $0.widthScale : nil
                    }
                    let branchVertices = leader.vertices.map {
                        Vector3(x: $0.x, y: -$0.y, z: $0.z)
                    }
                    let legacyHookDirection = legacyLeaderHookDirection(
                        for: leader,
                        branchVertices: branchVertices,
                        contentPosition: contentPosition)
                    let legacyHookLength = legacyHookDirection == nil
                        ? 0
                        : max(leader.textWidth + leaderInfo.effectiveTextOffset, 0)
                    let style = CADLeaderStyle(
                        name: leaderInfo.styleName,
                        pathType: leader.leaderType == 1 ? .spline : .straight,
                        arrowEnabled: leader.arrow != 0
                            && leaderInfo.effectiveArrowSize > 1e-9
                            && leaderInfo.arrowhead != .none,
                        arrowSize: leaderInfo.effectiveArrowSize,
                        arrowhead: leaderInfo.arrowhead,
                        arrowBlockName: leaderInfo.arrowhead == .custom ? leaderInfo.arrowBlockName : nil,
                        landingEnabled: legacyHookLength > 1e-9,
                        doglegEnabled: legacyHookLength > 1e-9,
                        doglegLength: legacyHookLength,
                        contentGap: leaderInfo.effectiveTextOffset,
                        textHeight: textEntity.flatMap { $0.height > 1e-9 ? $0.height : nil }
                            ?? max(leaderInfo.dimensionStyle.textHeight * leaderInfo.leaderScale, 0.0001),
                        textStyleName: textEntity?.style
                            ?? leaderInfo.dimensionStyle.textStyle
                            ?? "Standard",
                        blockScale: max(insertEntity?.xScale ?? 1, 0.0001),
                        blockRotation: insertEntity?.angle ?? 0)
                    let contentType: CADLeaderContentType = insertEntity == nil
                        ? (textEntity == nil ? .none : .mtext)
                        : .block
                    let data = CADLeaderData(
                        styleName: style.name,
                        branches: [CADLeaderBranch(
                            vertices: branchVertices,
                            doglegDirection: legacyHookDirection,
                            doglegLength: legacyHookLength > 1e-9 ? legacyHookLength : nil)],
                        contentType: contentType,
                        text: textEntity.map {
                            DXFEntityConverter.cleanTextFormatting(
                                $0.text,
                                entityType: $0.eType)
                        } ?? "",
                        blockName: insertEntity?.name,
                        contentPosition: contentPosition,
                        contentRotation: textEntity.map { -$0.angle_p * .pi / 180 }
                            ?? insertEntity.map { -$0.angle }
                            ?? 0,
                        textWidth: textWidth,
                        textAttachmentPoint: textAttachmentPoint,
                        isLegacyLeader: true,
                        styleOverrides: style)
                    var geometry = CADLeaderGeometry.build(
                        data: data,
                        style: style,
                        blockResolver: { resolveLeaderBlock(named: $0) })
                    var leaderXData = Self.entityStyleXData(from: entity, globalLineTypeScale: globalLineTypeScale)
                    if let clrdColor = leaderInfo.dimClrdColor {
                        geometry = geometry.map { prim in
                            if case .text = prim { return prim }
                            return Self.withReplacedPrimitiveColor(prim, clrdColor)
                        }
                        if contentType == .none, let clrdIndex = leaderInfo.dimClrd {
                            leaderXData["dxf.color"] = .string(String(
                                format: "#%02X%02X%02X", clrdColor.r, clrdColor.g, clrdColor.b))
                            leaderXData["dxf.colorIndex"] = .int(clrdIndex)
                        }
                    }
                    var cadEnt = CADEntity(
                        handle: UUID(),
                        layerID: layerID(for: entity),
                        localGeometry: geometry,
                        leaderData: CADLeaderDataBox(data),
                        transform: .identity,
                        xdata: leaderXData,
                        drawOrder: drawOrder)
                    cadEnt.drawOrder = drawOrder
                    converted.append(cadEnt)
                    continue
                }

                if let leader = entity as? DXFMLeaderEntity, !leader.branches.isEmpty {
                    let importedStyle = reader.mleaderStyles.first { $0.handle == leader.styleHandle }
                    let namedStyle = leaderStyleByHandle[leader.styleHandle]
                    let importedArrowBlockName = importedStyle.flatMap {
                        $0.arrowheadHandle == 0 ? nil : blockNameByHandle[$0.arrowheadHandle]
                    }
                    let importedArrowhead = Self.leaderArrowhead(blockName: importedArrowBlockName)
                    let templateStyle = namedStyle ?? CADLeaderStyle(
                        name: importedStyle?.name ?? leader.styleName,
                        pathType: leader.pathType == 2 ? .spline : (leader.pathType == 0 ? .none : .straight),
                        arrowEnabled: (importedStyle?.arrowSize ?? leader.arrowSize) > 0 && importedArrowhead != .none,
                        arrowSize: max(importedStyle?.arrowSize ?? leader.arrowSize, 0),
                        arrowhead: importedArrowhead,
                        arrowBlockName: importedArrowhead == .custom ? importedArrowBlockName : nil,
                        landingEnabled: importedStyle?.landingEnabled ?? leader.landingEnabled,
                        doglegEnabled: importedStyle?.doglegEnabled ?? leader.doglegEnabled,
                        doglegLength: max(importedStyle?.doglegLength ?? leader.doglegLength, 0),
                        contentGap: max(importedStyle?.landingGap ?? leader.landingGap, 0),
                        textHeight: max(importedStyle?.textHeight ?? leader.textHeight, 0.0001),
                        textStyleName: importedStyle.flatMap { textStyleNameByHandle[$0.textStyleHandle] } ?? "Standard",
                        textFrameEnabled: importedStyle?.textFrameEnabled ?? leader.textFrameEnabled,
                        textAlignment: Self.leaderTextAlignment(importedStyle?.textAlignment ?? leader.textAlignment),
                        textAngleType: Self.leaderTextAngleType(importedStyle?.textAngleType ?? leader.textAngleType),
                        textAttachmentDirection: Self.leaderAttachmentDirection(importedStyle?.attachmentDirection ?? leader.attachmentDirection),
                        leftAttachment: Self.leaderTextAttachment(importedStyle?.leftAttachment ?? leader.leftAttachment),
                        rightAttachment: Self.leaderTextAttachment(importedStyle?.rightAttachment ?? leader.rightAttachment),
                        topAttachment: Self.leaderTextAttachment(importedStyle?.topAttachment ?? leader.topAttachment),
                        bottomAttachment: Self.leaderTextAttachment(importedStyle?.bottomAttachment ?? leader.bottomAttachment),
                        alwaysLeftJustify: importedStyle?.alwaysLeftJustify ?? false,
                        maxLeaderPoints: importedStyle?.maxLeaderPoints ?? 2,
                        blockScale: max(importedStyle?.blockScale ?? leader.blockScale, 0.0001),
                        blockRotation: importedStyle?.blockRotation ?? leader.blockRotation)
                    let contextScale = leader.hasContextScale ? max(leader.contentScale, 1e-9) : 1
                    let firstBranchDoglegLength = leader.branches.compactMap(\.doglegLength).first
                    let entityArrowBlockName = leader.arrowheadHandle == 0
                        ? templateStyle.arrowBlockName
                        : blockNameByHandle[leader.arrowheadHandle]
                    let entityArrowhead = leader.arrowheadHandle == 0
                        ? (templateStyle.arrowhead ?? .closedFilled)
                        : Self.leaderArrowhead(blockName: entityArrowBlockName)
                    let effectiveStyle = CADLeaderStyle(
                        name: templateStyle.name,
                        pathType: leader.pathType == 2 ? .spline : (leader.pathType == 0 ? .none : .straight),
                        arrowEnabled: (leader.hasContextArrowSize ? leader.arrowSize : templateStyle.arrowSize) > 0
                            && entityArrowhead != .none,
                        arrowSize: max(
                            leader.hasContextArrowSize ? leader.arrowSize : templateStyle.arrowSize * contextScale,
                            0),
                        arrowhead: entityArrowhead,
                        arrowBlockName: entityArrowhead == .custom ? entityArrowBlockName : nil,
                        landingEnabled: leader.landingEnabled,
                        doglegEnabled: leader.doglegEnabled,
                        doglegLength: max(
                            firstBranchDoglegLength ?? templateStyle.doglegLength * contextScale,
                            0),
                        contentGap: max(
                            leader.hasContextLandingGap ? leader.landingGap : templateStyle.contentGap * contextScale,
                            0),
                        textHeight: max(
                            leader.hasContextTextHeight ? leader.textHeight : templateStyle.textHeight * contextScale,
                            0.0001),
                        textStyleName: textStyleNameByHandle[leader.textStyleHandle] ?? templateStyle.textStyleName,
                        textFrameEnabled: leader.textFrameEnabled || templateStyle.textFrameEnabled,
                        textAlignment: Self.leaderTextAlignment(leader.textAlignment),
                        textAngleType: Self.leaderTextAngleType(leader.textAngleType),
                        textAttachmentDirection: Self.leaderAttachmentDirection(leader.attachmentDirection),
                        leftAttachment: Self.leaderTextAttachment(leader.leftAttachment),
                        rightAttachment: Self.leaderTextAttachment(leader.rightAttachment),
                        topAttachment: Self.leaderTextAttachment(leader.topAttachment),
                        bottomAttachment: Self.leaderTextAttachment(leader.bottomAttachment),
                        alwaysLeftJustify: templateStyle.alwaysLeftJustify,
                        maxLeaderPoints: templateStyle.maxLeaderPoints,
                        blockScale: max(leader.blockScale, 0.0001),
                        blockRotation: leader.blockRotation)
                    let blockContentHandle = leader.blockContentHandle != 0
                        ? leader.blockContentHandle
                        : (importedStyle?.blockContentHandle ?? 0)
                    let blockNameFromHandle = blockContentHandle == 0
                        ? nil
                        : blockNameByHandle[blockContentHandle]
                    let requestedBlockName = blockNameFromHandle
                        ?? (leader.blockName.isEmpty ? nil : leader.blockName)
                    let resolvedContentBlock = requestedBlockName.flatMap {
                        resolveLeaderBlock(named: $0)
                    }
                    let blockName = resolvedContentBlock?.name ?? requestedBlockName
                    let contentType: CADLeaderContentType
                    switch leader.contentType {
                    case 0:
                        contentType = leader.text.isEmpty && blockName == nil ? .none : (blockName == nil ? .mtext : .block)
                    case 1:
                        contentType = blockName == nil ? .none : .block
                    default:
                        contentType = leader.text.isEmpty ? .none : .mtext
                    }
                    let blockAttributes: [CADLeaderBlockAttribute]? = {
                        guard contentType == .block, !leader.blockAttributes.isEmpty else { return nil }
                        let values = leader.blockAttributes.compactMap { override -> CADLeaderBlockAttribute? in
                            guard let definition = blockAttributeDefinitionByHandle[override.definitionHandle] else {
                                return nil
                            }
                            let definitionPrimitive: CADPrimitive? = {
                                if let block = resolvedContentBlock {
                                    for (index, primitive) in block.geometry.enumerated() {
                                        let xdata = block.primitiveXData[index] ?? [:]
                                        guard case .string(let type) = xdata["dxf.attributeType"],
                                              type.caseInsensitiveCompare("ATTDEF") == .orderedSame,
                                              case .string(let tag) = xdata["dxf.attributeTag"],
                                              tag.caseInsensitiveCompare(definition.attributeTag) == .orderedSame else {
                                            continue
                                        }
                                        return primitive
                                    }
                                }
                                let __pt999 = DXFProfile.tic()
                                let convertedDefinition = DXFEntityConverter
                                    .convertEntityToPrimitives(
                                        definition,
                                        bylayerColor: nil,
                                        showAttributeDefinitionTagWhenEmpty: true)
                                DXFProfile.toc(__pt999, "  -> convertEntityToPrimitives")
                                return convertedDefinition.first
                            }()
                            guard let definitionPrimitive,
                                  case .text(
                                    let position,
                                    _,
                                    let height,
                                    let rotation,
                                    let styleName,
                                    let alignH,
                                    let alignV,
                                    _,
                                    _
                                  ) = definitionPrimitive else {
                                return nil
                            }
                            return CADLeaderBlockAttribute(
                                definitionHandle: override.definitionHandle,
                                tag: definition.attributeTag,
                                text: override.text,
                                position: position,
                                height: height > 0 ? height : effectiveStyle.textHeight,
                                rotation: rotation,
                                styleName: styleName ?? definition.style,
                                alignH: alignH,
                                alignV: alignV,
                                index: override.index,
                                width: override.width)
                        }
                        return values.isEmpty ? nil : values
                    }()
                    let blockContentPrimitives: [CADLeaderBlockPrimitive]? = {
                        guard let block = resolvedContentBlock else { return nil }
                        let snapshot = block.geometry.enumerated().compactMap {
                            index, primitive -> CADLeaderBlockPrimitive? in
                            let xdata = block.primitiveXData[index] ?? [:]
                            guard !Self.isNonconstantAttributeDefinition(xdata) else {
                                return nil
                            }
                            return CADLeaderBlockPrimitive(primitive: primitive)
                        }
                        return snapshot.isEmpty ? nil : snapshot
                    }()
                    let data = CADLeaderData(
                        styleName: effectiveStyle.name,
                        branches: leader.branches.map { branch in
                            let branchArrowBlockName = branch.arrowheadHandle == 0
                                ? nil
                                : blockNameByHandle[branch.arrowheadHandle]
                            let branchArrowhead = branch.arrowheadHandle == 0
                                ? nil
                                : Self.leaderArrowhead(blockName: branchArrowBlockName)
                            return CADLeaderBranch(
                                vertices: branch.vertices.map { Vector3(x: $0.x, y: -$0.y, z: $0.z) },
                                doglegDirection: branch.doglegDirection.map {
                                    Vector3(x: $0.x, y: -$0.y, z: $0.z)
                                },
                                doglegLength: branch.doglegLength,
                                leaderLineIndex: branch.leaderLineIndex,
                                arrowhead: branchArrowhead,
                                arrowBlockName: branchArrowhead == .custom ? branchArrowBlockName : nil)
                        },
                        contentType: contentType,
                        text: DXFEntityConverter.cleanMTextFormatting(leader.text),
                        sourceText: leader.text,
                        blockName: blockName,
                        contentPosition: Vector3(
                            x: leader.textPosition.x,
                            y: -leader.textPosition.y,
                            z: leader.textPosition.z),
                        contentBasePosition: leader.contentBasePosition.map {
                            Vector3(x: $0.x, y: -$0.y, z: $0.z)
                        },
                        contentRotation: -leader.textRotation,
                        textWidth: leader.textWidth > 0 ? leader.textWidth : nil,
                        textDirection: Vector3(
                            x: leader.textDirection.x,
                            y: -leader.textDirection.y,
                            z: leader.textDirection.z),
                        textDirectionNegative: leader.textDirectionNegative,
                        textAttachmentPoint: leader.textAttachmentPoint,
                        textAttachment: Self.leaderTextAttachment(leader.textAttachment),
                        textFlowDirection: leader.textFlowDirection,
                        blockAttributes: blockAttributes,
                        blockContentPrimitives: blockContentPrimitives,
                        styleOverrides: effectiveStyle)
                    let geometry = CADLeaderGeometry.build(
                        data: data,
                        style: effectiveStyle,
                        blockResolver: { resolveLeaderBlock(named: $0) })
                    var cadEnt = CADEntity(
                        handle: UUID(),
                        layerID: layerID(for: entity),
                        localGeometry: geometry,
                        leaderData: CADLeaderDataBox(data),
                        transform: .identity,
                        xdata: Self.entityStyleXData(from: entity, globalLineTypeScale: globalLineTypeScale),
                        drawOrder: drawOrder)
                    cadEnt.drawOrder = drawOrder
                    converted.append(cadEnt)
                    continue
                }

                if let insert = entity as? DXFInsertEntity,
                   let blockID = blockNameToID[insert.name],
                   let block = blockByID[blockID] {
                    let columns = max(1, insert.colCount)
                    let rows = max(1, insert.rowCount)
                    let insertAttributeValues = Self.attributeValues(
                        from: insert, block: block)
                    let arrayXData = Self.arrayXData(from: insert)
                    if let groupID = arrayXData.groupID {
                        if arrayXData.role == "I" || seenArrayGroups.contains(groupID) {
                            continue
                        }
                        if arrayXData.role == "M",
                           let payload = CADArrayDXFCodec.decode(arrayXData.payloadChunks),
                           let containerTransform = payload.transform {
                            seenArrayGroups.insert(groupID)
                            var arrayData = payload.data
                            arrayData.pathEntityHandle = nil
                            var cadEnt = CADEntity(
                                handle: UUID(),
                                layerID: layerID(for: entity),
                                blockID: blockID,
                                arrayData: arrayData,
                                transform: containerTransform,
                                xdata: Self.entityStyleXData(
                                    from: entity,
                                    globalLineTypeScale: globalLineTypeScale),
                                attributeValues: insertAttributeValues,
                                drawOrder: drawOrder,
                                localBoundingBox: arrayData.localBoundingBox(
                                    source: block.localBoundingBox,
                                    pathPoints: arrayData.cachedPath))
                            cadEnt.drawOrder = drawOrder
                            converted.append(cadEnt)
                            continue
                        }
                    }

                    if columns > 1 || rows > 1 {
                        let sx = abs(insert.xScale) > 1e-12 ? insert.xScale : 1.0
                        let rawSY = abs(insert.yScale) > 1e-12 ? insert.yScale : 1.0
                        let effectiveSY = insert.haveExtrusion && insert.extrusion.z < 0 ? -rawSY : rawSY
                        let transform = Self.insertTransform(insert)
                        let arrayData = CADArrayData.rectangular(
                            columns: columns,
                            rows: rows,
                            columnSpacing: insert.colSpace / sx,
                            rowSpacing: -insert.rowSpace / effectiveSY)
                        var cadEnt = CADEntity(
                            handle: UUID(),
                            layerID: layerID(for: entity),
                            blockID: blockID,
                            arrayData: arrayData,
                            transform: transform,
                            xdata: Self.entityStyleXData(
                                from: entity,
                                globalLineTypeScale: globalLineTypeScale),
                            attributeValues: insertAttributeValues,
                            drawOrder: drawOrder,
                            localBoundingBox: arrayData.localBoundingBox(
                                source: block.localBoundingBox))
                        if let clipData = Self.spatialFilterClipData(for: insert, reader: reader) {
                            CADClipMetadata.set(clipData, on: &cadEnt)
                        }
                        cadEnt.drawOrder = drawOrder
                        converted.append(cadEnt)
                    } else {
                        var cadEnt = CADEntity(
                            handle: UUID(),
                            layerID: layerID(for: entity),
                            blockID: blockID,
                            localGeometry: nil,
                            transform: Self.insertTransform(insert),
                            xdata: Self.entityStyleXData(
                                from: entity,
                                globalLineTypeScale: globalLineTypeScale),
                            attributeValues: insertAttributeValues,
                            drawOrder: drawOrder,
                            localBoundingBox: block.localBoundingBox)
                        if let clipData = Self.spatialFilterClipData(for: insert, reader: reader) {
                            CADClipMetadata.set(clipData, on: &cadEnt)
                        }
                        cadEnt.drawOrder = drawOrder
                        converted.append(cadEnt)
                    }

                    // ATTRIBs now live on the insert as values (rendered from
                    // the block's definitions); they are no longer flattened
                    // into standalone text entities.
                    continue
                }

                if let dimension = entity as? DXFDimensionEntity {
                    var metadata = Self.dimensionMetadata(from: dimension)
                    if let blockID = blockNameToID[dimension.name],
                       let block = blockByID[blockID] {
                        metadata = Self.preservingCachedDimensionText(
                            metadata,
                            block: block,
                            dimensionStyles: dimensionStyles)
                        let cloneOffset = Self.dimensionCloneOffset(for: dimension)
                        let dimTransform: Transform3D = (abs(cloneOffset.x) > 1e-12
                            || abs(cloneOffset.y) > 1e-12
                            || abs(cloneOffset.z) > 1e-12)
                            ? .translated(by: cloneOffset)
                            : .identity
                        var cadEnt = CADEntity(
                            handle: UUID(),
                            layerID: layerID(for: entity),
                            blockID: blockID,
                            localGeometry: nil,
                            transform: dimTransform,
                            xdata: Self.entityStyleXData(
                                from: entity,
                                globalLineTypeScale: globalLineTypeScale),
                            drawOrder: drawOrder,
                            localBoundingBox: block.localBoundingBox)
                        cadEnt.dimensionMetadata = metadata.map(CADDimensionMetadataBox.init)
                        cadEnt.drawOrder = drawOrder
                        converted.append(cadEnt)
                        continue
                    }

                    let __pt1239 = DXFProfile.tic()
                    let primitives = DXFEntityConverter.convertEntityToPrimitives(
                        entity,
                        bylayerColor: nil)
                    DXFProfile.toc(__pt1239, "  -> convertEntityToPrimitives")
                    var cadEnt = CADEntity(
                        handle: UUID(),
                        layerID: layerID(for: entity),
                        blockID: nil,
                        localGeometry: primitives,
                        transform: .identity,
                        xdata: Self.entityStyleXData(
                            from: entity,
                            globalLineTypeScale: globalLineTypeScale))
                    cadEnt.dimensionMetadata = metadata.map(CADDimensionMetadataBox.init)
                    cadEnt.drawOrder = drawOrder
                    converted.append(cadEnt)
                    continue
                }

                let __pt1257 = DXFProfile.tic()
                let primitives = DXFEntityConverter.convertEntityToPrimitives(
                    entity,
                    bylayerColor: nil,
                    showAttributeDefinitionTagWhenEmpty: entity.eType == .aTTDEF)
                DXFProfile.toc(__pt1257, "  -> convertEntityToPrimitives")
                // ACIS passthrough: a REGION carrying modeler data becomes
                // an (uneditable, render-empty) region entity retaining the
                // opaque body for byte-faithful export. Truly empty
                // REGIONs still fall through to the skip below.
                var passthroughXData: [String: XDataValue] = [:]
                if let region = entity as? DXFRegionEntity,
                   !region.acisLines.isEmpty {
                    var marker = CADEntity(
                        layerID: UUID(),
                        localGeometry: [],
                        transform: .identity)
                    CADRegion.markAcisBlob(
                        &marker,
                        version: region.acisVersion,
                        lines: region.acisLines)
                    passthroughXData = marker.xdata
                }
                guard !primitives.isEmpty || entity.eType == .pOINT
                    || !passthroughXData.isEmpty else { continue }
                let normalized = Self.normalizedStandaloneTextGeometry(primitives)
                var styledXData = Self.entityStyleXData(
                    from: entity,
                    globalLineTypeScale: globalLineTypeScale)
                styledXData.merge(passthroughXData) { current, _ in current }
                var cadEnt = CADEntity(
                    handle: UUID(),
                    layerID: layerID(for: entity),
                    blockID: nil,
                    localGeometry: normalized.geometry,
                    transform: normalized.transform,
                    xdata: styledXData)
                if let underlay = entity as? DXFUnderlayEntity {
                    var params = CADPdfUnderlayParams()
                    params.scaleX = underlay.scaleX
                    params.scaleY = underlay.scaleY
                    params.rotation = -underlay.rotationDeg * .pi / 180
                    params.contrast = underlay.contrast
                    params.fade = underlay.fade
                    params.isOn = underlay.flags & 2 != 0
                    params.monochrome = underlay.flags & 4 != 0
                    CADPdfUnderlayMetadata.set(params, on: &cadEnt)
                    cadEnt.xdata[CADClipMetadata.underlayTypeKey] = .string("PDF")
                }
                cadEnt.drawOrder = drawOrder
                converted.append(cadEnt)
            }

            DXFProfile.mark("  convertEntities: draw-order + entity loop")
            Self.applyPlotStyleNames(
                to: &converted,
                dictionaryNameByHandle: reader.objectDictionaryNameByHandle)
            return converted
        }

        func entitiesOwned(by ownerHandle: UInt32) -> [DXFEntity] {
            guard ownerHandle != 0 else { return [] }
            var acceptedOwners: Set<UInt32> = [ownerHandle]
            var includedIndices: Set<Int> = []
            var addedEntity = true

            while addedEntity {
                addedEntity = false
                for (index, entity) in reader.entities.enumerated()
                    where !includedIndices.contains(index)
                        && acceptedOwners.contains(entity.parentHandle) {
                    includedIndices.insert(index)
                    if entity.handle != 0 { acceptedOwners.insert(entity.handle) }
                    addedEntity = true
                }
            }

            return reader.entities.enumerated().compactMap { index, entity in
                includedIndices.contains(index) ? entity : nil
            }
        }

        func sourceEntities(for layout: DXFLayoutEntry) -> [DXFEntity] {
            var result: [DXFEntity] = []
            var seenHandles: Set<UInt32> = []
            var seenObjects: Set<ObjectIdentifier> = []

            func appendUnique(_ entities: [DXFEntity]) {
                for entity in entities {
                    if entity.handle != 0 {
                        guard seenHandles.insert(entity.handle).inserted else { continue }
                    } else {
                        guard seenObjects.insert(ObjectIdentifier(entity)).inserted else { continue }
                    }
                    result.append(entity)
                }
            }

            appendUnique(entitiesOwned(by: layout.blockRecordHandle))

            let blockName = blockNameByHandle[layout.blockRecordHandle]
            if let blockName, let block = blockByName[blockName] {
                appendUnique(block.entities)
            }

            if layout.name.caseInsensitiveCompare("Model") != .orderedSame,
               blockName?.caseInsensitiveCompare("*Paper_Space") == .orderedSame {
                appendUnique(reader.entities.filter { $0.space == 1 })
            }

            return result
        }

        DXFProfile.mark("tail start (linetypes)")
        DXFProfile.dump("primitive accumulators so far")

        var linetypePatterns: [String: [Double]] = [:]
        for ltype in reader.ltypes {
            let key = ltype.name
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            if !key.isEmpty {
                linetypePatterns[key] = ltype.path
            }
        }

        let modelEntities: [CADEntity]
        let views: [DXFDrawingView]
        var groupStaging: [String: [UUID]] = [:]

        if reader.layouts.isEmpty {
            let modelOwnerHandle = blockHandleByName["*MODEL_SPACE"] ?? 0
            modelEntities = strippingGroupStaging(convertEntities(
                reader.entities,
                ownerHandle: modelOwnerHandle), stagingInto: &groupStaging)
            views = [DXFDrawingView(
                name: "Model",
                kind: .model,
                entities: modelEntities)]
        } else {
            let orderedLayouts = reader.layouts.sorted { lhs, rhs in
                if lhs.tabOrder != rhs.tabOrder { return lhs.tabOrder < rhs.tabOrder }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            let modelLayout = orderedLayouts.first {
                $0.name.caseInsensitiveCompare("Model") == .orderedSame
            }

            let modelSource: [DXFEntity]
            if let modelLayout {
                let layoutSource = sourceEntities(for: modelLayout)
                modelSource = layoutSource.isEmpty
                    ? reader.entities.filter { $0.space == 0 }
                    : layoutSource
            } else {
                modelSource = reader.entities.filter { $0.space == 0 }
            }
            modelEntities = strippingGroupStaging(convertEntities(
                modelSource,
                ownerHandle: modelLayout?.blockRecordHandle
                    ?? blockHandleByName["*MODEL_SPACE"]
                    ?? 0), stagingInto: &groupStaging)

            let modelPlotSettings = modelLayout.map { CADPlotSettings(layout: $0) }
            let modelLayoutSettings = modelPlotSettings?.layoutSettings

            var importedViews: [DXFDrawingView] = [DXFDrawingView(
                name: modelLayout?.name ?? "Model",
                kind: .model,
                entities: modelEntities,
                layoutSettings: modelLayoutSettings,
                plotSettings: modelPlotSettings)]

            let fallbackSettings: CADPlotSettings? = {
                // 1. Another paper-space layout with standard paper units (inches=0 or mm=1)
                if let standardPaperLayout = orderedLayouts.first(where: {
                    $0.name.caseInsensitiveCompare("Model") != .orderedSame
                        && ($0.paperWidthMM ?? 0) > 0 && ($0.paperHeightMM ?? 0) > 0
                        && ($0.plotPaperUnits == 0 || $0.plotPaperUnits == 1)
                }) {
                    return CADPlotSettings(layout: standardPaperLayout)
                }
                // 2. Model's plot settings if configured
                if let modelPlotSettings, modelPlotSettings.paperWidthMM > 0, modelPlotSettings.paperHeightMM > 0 {
                    return modelPlotSettings
                }
                // 3. Named plot settings entries
                if let named = reader.plotSettingsEntries.first(where: { $0.settings.paperWidthMM > 0 && $0.settings.paperHeightMM > 0 }) {
                    return named.settings
                }
                // 4. Any paper-space layout with non-zero paper dimensions
                if let anyPaperLayout = orderedLayouts.first(where: {
                    $0.name.caseInsensitiveCompare("Model") != .orderedSame
                        && ($0.paperWidthMM ?? 0) > 0 && ($0.paperHeightMM ?? 0) > 0
                }) {
                    return CADPlotSettings(layout: anyPaperLayout)
                }
                return nil
            }()

            for layout in orderedLayouts where
                layout.name.caseInsensitiveCompare("Model") != .orderedSame {
                let paperSource = sourceEntities(for: layout)
                // Paper-space membership is kept per view: staging lands on
                // the sheet's DXFDrawingView.groups. Projected model copies
                // are built separately below and never join groups.
                var viewGroupStaging: [String: [UUID]] = [:]
                var paperEntities = strippingGroupStaging(convertEntities(
                    paperSource,
                    ownerHandle: layout.blockRecordHandle),
                    stagingInto: &viewGroupStaging)
                let paperDrawOrderOffset = modelEntities.count + 1
                for index in paperEntities.indices where paperEntities[index].drawOrder != Int.max {
                    paperEntities[index].drawOrder += paperDrawOrderOffset
                }

                var projectedEntities: [CADEntity] = []
                let floatingPairs = Self.normalizedFloatingViewports(from: paperSource)
                let usableFloating = floatingPairs.map(\.viewport).filter(\.isUsable)
                // The overall paper-space viewport (ID 1) describes the
                // sheet itself, not a floating model view. Projecting model
                // space through it overlays a duplicate copy of any sheet
                // geometry that also exists in model space, so it must never
                // drive projection, even when it is the only viewport present.
                // Panned legacy viewports are recentered on the model title
                // frame first, so projection, picking, and stored definitions
                // all share the corrected view. The layout's own plot fields
                // gate the repair; effective settings agree on configured
                // sheets and normalize unconfigured ones to Layout (no fire).
                let viewports = Self.recenteredLegacyFloatingViewports(
                    usableFloating,
                    settings: CADPlotSettings(layout: layout),
                    modelEntities: modelEntities,
                    sheetName: layout.name)
                // Full definitions (including OFF viewports) persist even
                // though OFF viewports project no geometry; usable ones keep
                // the recentered view above.
                let storedSheetViewports = floatingPairs.map { pair in
                    viewports.first(where: { $0.id == pair.viewport.id }) ?? pair.viewport
                }
                // Phase 3: per-viewport layer deltas from VIEWPORT 331
                // (frozen layers) and ZEPHYR_VP records (style overrides).
                // Only projecting (usable, non-system) viewports contribute.
                // OFF viewports contribute no geometry but their definitions
                // survive via storedViewportDefinitions; their deltas have no
                // live key until the viewport is turned back on.
                let sheetViewportOverrides: ViewportOverrideMap = {
                    var map: ViewportOverrideMap = [:]
                    var layerNameByHandle: [UInt32: String] = [:]
                    for table in reader.layers where table.handle != 0 {
                        if layerNameByHandle[table.handle] == nil {
                            layerNameByHandle[table.handle] = table.name
                        }
                    }
                    func layerKey(for name: String) -> String? {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty,
                              let id = layerNameToID[trimmed.uppercased()] else { return nil }
                        return ViewportIdentity.layerKey(id)
                    }
                    for (entity, viewport) in floatingPairs where viewport.isUsable {
                        let key = viewport.stableID
                        var deltas = map[key] ?? [:]
                        for handle in entity.frozenLayerHandles {
                            guard handle != 0,
                                  let name = layerNameByHandle[handle],
                                  let lkey = layerKey(for: name) else { continue }
                            var current = deltas[lkey] ?? ViewportLayerOverride()
                            current.frozen = true
                            deltas[lkey] = current
                        }
                        for record in entity.overrideRecords {
                            guard let (name, parsed) = ViewportOverrideRecord.decode(record),
                                  let lkey = layerKey(for: name) else { continue }
                            var current = deltas[lkey] ?? ViewportLayerOverride()
                            let wasFrozen = current.frozen
                            current = parsed
                            current.frozen = wasFrozen || parsed.frozen
                            if !current.isEmpty { deltas[lkey] = current }
                        }
                        if !deltas.isEmpty { map[key] = deltas }
                    }
                    return map
                }()

                for viewport in viewports {
                    let projection = viewport.modelToPaperTransform
                    // Xref INSERTs have empty import-time bounds and
                    // would be culled forever; always project them and
                    // let bounds resync fix them up after loading.
                    let xrefBlockIDs = Set(pendingXrefs.map(\.blockHandle))
                    for modelEntity in modelEntities
                    where viewport.intersects(modelEntity)
                        || (modelEntity.blockID.map { xrefBlockIDs.contains($0) } ?? false) {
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

                // Synthetic fit projection is only a fallback for effectively
                // empty sheets (e.g. Model-only drawings whose layouts carry no
                // paper geometry). When the sheet already has its own title
                // block/geometry, projecting all of model space on top doubles
                // the sheet. Only real, visible vector content counts: VIEWPORT
                // entities convert to zero primitives, invisible (60=1) entities
                // never draw, and a lone raster image (e.g. a signature scan
                // whose file is long gone) is not drafted sheet geometry.
                // A sheet holding just those still gets the model fit, matching
                // what the Autodesk viewer shows for such legacy layouts.
                let paperHasDraftedContent = paperSource.contains { entity in
                    guard entity.visible else { return false }
                    if entity is DXFViewportEntity { return false }
                    if entity is DXFImageEntity { return false }
                    if entity is DXFUnderlayEntity { return false }
                    return true
                }
                let hasConfiguredPaper = (layout.paperWidthMM ?? 0) > 0 && (layout.paperHeightMM ?? 0) > 0
                let effectivePlotSettings: CADPlotSettings
                if hasConfiguredPaper {
                    effectivePlotSettings = CADPlotSettings(layout: layout)
                } else if let fallback = fallbackSettings {
                    var s = fallback
                    s.pageSetupName = layout.pageSetupName.isEmpty ? fallback.pageSetupName : layout.pageSetupName
                    // Unconfigured paper-space layouts inherit the physical media size & margins,
                    // but their paper-space plot scale is always 1:1 layout plotting.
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
                    effectivePlotSettings = CADPlotSettings(layout: layout)
                }
                let layoutSettings = effectivePlotSettings.layoutSettings

                if viewports.isEmpty,
                   !paperHasDraftedContent,
                   let projection = Self.defaultLayoutProjection(
                    layout: layout,
                    effectivePlotSettings: effectivePlotSettings,
                    modelEntities: modelEntities,
                    header: reader.header) {
                    let projectionString = Self.viewportProjectionString(projection)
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
                            xdata: syntheticViewportXData(modelEntity.xdata, projectionString: projectionString),
                            drawOrder: projectedDrawOrder,
                            localBoundingBox: modelEntity.localBoundingBox,
                            anchorPoints: modelEntity.anchorPoints))
                    }
                }

                Self.applyPlotStyleNames(
                    to: &projectedEntities,
                    dictionaryNameByHandle: reader.objectDictionaryNameByHandle)
                importedViews.append(DXFDrawingView(
                    name: layout.name,
                    kind: .sheet,
                    entities: projectedEntities + paperEntities,
                    backgroundColor: .white,
                    layoutSettings: layoutSettings,
                    groups: viewGroupStaging.map { CADGroup(name: $0.key, members: $0.value) },
                    plotSettings: effectivePlotSettings,
                    viewportOverrides: sheetViewportOverrides,
                    storedViewportDefinitions: storedSheetViewports))
            }
            views = importedViews
        }

        DXFProfile.mark("tail: views + viewport projection")
        DXFProfile.mark("convertDXFToCAD done")
        let paperSpaceLinetypeScale: Int = {
            if let value = reader.header.headerVars["$PSLTSCALE"] as? Int { return value == 0 ? 0 : 1 }
            if let value = reader.header.headerVars["$PSLTSCALE"] as? Int32 { return value == 0 ? 0 : 1 }
            return 1
        }()
        let pstyleMode: Int = {
            if let value = reader.header.headerVars["$PSTYLEMODE"] as? Int { return value == 0 ? 0 : 1 }
            if let value = reader.header.headerVars["$PSTYLEMODE"] as? Int32 { return value == 0 ? 0 : 1 }
            return 1
        }()
        // The *ACTIVE VPORT is the Model-space camera active at save time.
        // Only plan (top-down), untwisted records are usable: anything else
        // cannot map onto the 2D camera, and the open-flow overlap gate
        // rejects stale records that miss the content.
        // Deliberately uses the record's view center WITHOUT adding
        // view_target: converters (ODA included) demonstrably emit records
        // whose target+center contradicts the file's own save-time preview
        // thumbnail (Vivienda Unifamiliar 2: combined it frames a zoomed-in
        // partial view while the thumbnail shows the full drawing), so a
        // combined restore would lock onto stale data. The overlap gate plus
        // extents fallback matches what web viewers observably do; desktop
        // AutoCAD restores such records blindly, staleness included.
        let modelSavedView: SavedModelView? = {
            guard let active = reader.vports.first(where: {
                $0.name.caseInsensitiveCompare("*ACTIVE") == .orderedSame
            }) else { return nil }
            // Direction vectors are not guaranteed unit-length (converters
            // have emitted magnitudes in the hundreds), so normalize before
            // the top-down check instead of comparing the raw components.
            let dirLen = (active.viewDir.x * active.viewDir.x
                + active.viewDir.y * active.viewDir.y
                + active.viewDir.z * active.viewDir.z).squareRoot()
            guard dirLen.isFinite, dirLen > 1e-12,
                  abs(active.viewDir.x / dirLen) < 1e-9,
                  abs(active.viewDir.y / dirLen) < 1e-9,
                  active.viewDir.z / dirLen > 1 - 1e-9,
                  abs(active.twistAngle) < 1e-9,
                  active.center.x.isFinite,
                  active.center.y.isFinite,
                  active.height.isFinite,
                  active.height > 1e-9 else { return nil }
            let center = Self.cadPoint(Vector3(x: active.center.x, y: active.center.y, z: 0))
            return SavedModelView(centerX: center.x, centerY: center.y, height: active.height)
        }()
        return DXFImportResult(
            layers: layers,
            blocks: blocks,
            entities: modelEntities,
            textStyles: textStyles,
            linetypePatterns: linetypePatterns,
            dimensionStyles: dimensionStyles,
            leaderStyles: leaderStyles,
            mlineStyles: mlineStyles,
            views: views,
            roundTripPayload: DXFRoundTripPayload(
                sourceAcadVersion: reader.versionRaw.isEmpty
                    ? reader.version.rawValue
                    : reader.versionRaw,
                classes: reader.rawClasses,
                tables: reader.rawTables,
                objects: reader.rawObjects,
                nativeEntities: reader.rawNativeEntities,
                acdsData: reader.rawACDSData),
            insBase: Vector3(
                x: reader.header.insBase.x,
                y: -reader.header.insBase.y,
                z: reader.header.insBase.z),
            insUnits: reader.header.insUnits,
            pendingXrefs: pendingXrefs,
            imageDefinitions: imageDefinitions,
            pdfDefinitions: pdfDefinitions,
            groups: groupStaging.map { CADGroup(name: $0.key, members: $0.value) },
            paperSpaceLinetypeScale: paperSpaceLinetypeScale,
            pstyleMode: pstyleMode,
            namedPageSetups: reader.plotSettingsEntries.map {
                CADNamedPageSetup(name: $0.name, settings: $0.settings, isModelType: $0.isModelType)
            },
            modelSavedView: modelSavedView)
    }

    /// Moves `CADGroup.stagingPrefix` keys staged during conversion out of
    /// entity xdata into `staging` (name → member handles), returning
    /// entities with clean xdata.
    private static func strippingGroupStaging(
        _ entities: [CADEntity], stagingInto staging: inout [String: [UUID]]
    ) -> [CADEntity] {
        entities.map { entity in
            var copy = entity
            for key in copy.xdata.keys where key.hasPrefix(CADGroup.stagingPrefix) {
                let name = String(key.dropFirst(CADGroup.stagingPrefix.count))
                if !name.isEmpty {
                    staging[name, default: []].append(copy.handle)
                }
                copy.xdata.removeValue(forKey: key)
            }
            return copy
        }
    }

    private static func arrayXData(
        from entity: DXFEntity
    ) -> (groupID: UUID?, role: String?, payloadChunks: [String]) {
        var active = false
        var values: [String] = []
        for pair in entity.extendedData {
            if pair.code == 1001 {
                active = (pair.value as? String)?.caseInsensitiveCompare(
                    CADArrayDXFCodec.appID) == .orderedSame
                continue
            }
            if active, pair.code == 1000, let value = pair.value as? String {
                values.append(value)
            }
        }
        guard values.contains(CADArrayDXFCodec.marker) else { return (nil, nil, []) }
        let groupID = values.first(where: { $0.hasPrefix("G:") })
            .flatMap { UUID(uuidString: String($0.dropFirst(2))) }
        let role = values.first(where: { $0.hasPrefix("R:") })
            .map { String($0.dropFirst(2)) }
        return (groupID, role, values.filter { $0.hasPrefix("D:") })
    }

    private static func revisionCloudXData(
        from entity: DXFEntity
    ) -> [String: XDataValue] {
        guard entity is DXFLWPolylineEntity || entity is DXFPolylineEntity else {
            return [:]
        }

        var active = false
        var found = false
        var styleCode: Int?
        var approximateArcLength: Double?

        for pair in entity.extendedData {
            if pair.code == 1001 {
                active = (pair.value as? String)?.caseInsensitiveCompare(
                    RevCloudDXFCodec.appID) == .orderedSame
                if active { found = true }
                continue
            }
            guard active else { continue }

            switch pair.code {
            case 1070 where styleCode == nil:
                if let value = pair.value as? Int {
                    styleCode = value
                } else if let value = pair.value as? Int32 {
                    styleCode = Int(value)
                } else if let value = pair.value as? Double {
                    styleCode = Int(value)
                }

            case 1040 where approximateArcLength == nil:
                if let value = pair.value as? Double {
                    approximateArcLength = value
                } else if let value = pair.value as? Int {
                    approximateArcLength = Double(value)
                } else if let value = pair.value as? Int32 {
                    approximateArcLength = Double(value)
                }

            default:
                break
            }
        }

        guard found else { return [:] }

        var xdata: [String: XDataValue] = [
            "zephyr.revcloud": .bool(true)
        ]
        if let styleCode {
            xdata["zephyr.revcloud.dxfStyleCode"] = .int(styleCode)
            xdata["zephyr.revcloud.style"] = .string(
                RevCloudDXFCodec.style(for: styleCode).rawValue)
        }
        if let approximateArcLength, approximateArcLength > 0 {
            xdata["zephyr.revcloud.arcLength"] = .double(approximateArcLength)
        }

        let isClosed: Bool
        if let lw = entity as? DXFLWPolylineEntity {
            isClosed = (lw.flags & 0x01) != 0
        } else if let polyline = entity as? DXFPolylineEntity {
            isClosed = (polyline.flags & 0x01) != 0
        } else {
            isClosed = false
        }
        if isClosed {
            xdata["dxf.closed"] = .bool(true)
        }
        return xdata
    }

    private static func entityStyleXData(
        from entity: DXFEntity,
        globalLineTypeScale: Double
    ) -> [String: XDataValue] {
        var xdata: [String: XDataValue] = [:]

        if entity.color24 >= 0 || (entity.color > 0 && entity.color < 256) {
            let color = DXFColorTable.aciToRGBA(entity.color, color24: entity.color24)
            xdata["dxf.color"] = .string(String(
                format: "#%02X%02X%02X", color.r, color.g, color.b))
            // Record the color source so later stages can tell explicit
            // TrueColor apart from ACI indices (AutoCAD parity: only ACI
            // white inverts on light backgrounds; TrueColor white is raw).
            if entity.color24 >= 0 {
                xdata["dxf.color24"] = .int(Int(entity.color24))
                xdata["dxf.isTrueColor"] = .int(1)
            } else {
                xdata["dxf.colorIndex"] = .int(Int(entity.color))
            }
        }
        if let opacity = DXFColorTable.explicitTransparencyToOpacity(entity.transparency) {
            xdata["dxf.opacity"] = .double(opacity)
        }

        let lineType = entity.lineType.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lineType.isEmpty {
            xdata["dxf.lineType"] = .string(lineType)
        }

        if entity.lWeight.dxfInt >= 0 {
            xdata["dxf.lineWeight"] = .double(
                DXFColorTable.lineWeightToMM(Double(entity.lWeight.dxfInt)))
        }

        let entityLineTypeScale = entity.ltypeScale > 0 ? entity.ltypeScale : 1.0
        xdata["dxf.lineTypeScale"] = .double(entityLineTypeScale * globalLineTypeScale)

        if let width = Self.polylineDisplayWidth(from: entity) {
            xdata["dxf.polylineWidth"] = .double(width)
        }

        if entity.handle != 0 {
            xdata["dxf.handle"] = .string(
                String(entity.handle, radix: 16).uppercased())
        }
        if entity.plotStyleHandle != 0 {
            xdata["dxf.plotStyleHandle"] = .string(
                String(entity.plotStyleHandle, radix: 16).uppercased())
        }
        if !entity.colorName.isEmpty {
            xdata["dxf.colorName"] = .string(entity.colorName)
        }
        if let mline = entity as? DXFMlineEntity {
            if !mline.styleName.isEmpty {
                xdata["dxf.mlineStyle"] = .string(mline.styleName)
            }
            xdata["dxf.mlineScale"] = .double(mline.scale)
            xdata["dxf.mlineJustification"] = .int(mline.justification)
            xdata["dxf.mlineClosed"] = .int((mline.flags & 2) != 0 ? 1 : 0)
            // Centerline in model space (Y-flipped like all imported
            // geometry) so the writers can rebuild MLINE vertices.
            let centerline = mline.vertices.map { vertex in
                Vector3(
                    x: vertex.position.x,
                    y: -vertex.position.y,
                    z: vertex.position.z)
            }
            if centerline.count >= 2 {
                xdata["dxf.mlineCenterline"] = .string(
                    MlineMath.encodeCenterline(centerline))
            }
        }

        if let text = entity as? DXFTextEntity {
            let displayText: String
            if text.eType == .aTTDEF, !text.attributeTag.isEmpty {
                displayText = text.attributeTag
            } else {
                displayText = text.text
            }
            xdata["dxf.text"] = .string(
                DXFEntityConverter.cleanTextFormatting(
                    displayText,
                    entityType: text.eType))
            xdata["dxf.textEntityType"] = .string(text.eType.rawValue)
            xdata["dxf.textHeight"] = .double(text.height)
            xdata["dxf.textHeightOverride"] = .int(text.hasExplicitHeight ? 1 : 0)
            xdata["dxf.textStyle"] = .string(text.style)
            var alignHValue = text.alignH
            var alignVValue = text.alignV
            if text.eType == .mTEXT {
                // Group 71 on MTEXT is the 1-9 attachment point, not
                // TEXT-style justification: decompose it exactly like the
                // geometry converter so the bridge renders the same anchor.
                switch text.textGen {
                case 1, 4, 7: alignHValue = 0
                case 2, 5, 8: alignHValue = 1
                case 3, 6, 9: alignHValue = 2
                default: alignHValue = 0
                }
                switch text.textGen {
                case 1...3: alignVValue = 3
                case 4...6: alignVValue = 2
                case 7...9: alignVValue = 1
                default: alignVValue = 3
                }
            }
            xdata["dxf.alignH"] = .int(alignHValue)
            xdata["dxf.alignV"] = .int(alignVValue)
            if text.eType != .mTEXT, alignHValue == 3 || alignHValue == 5 {
                // Fit (5) / Aligned (3): keep the group 10 -> 11 span so
                // renderers can scale the string between the two points.
                let span = hypot(
                    text.secPoint.x - text.basePoint.x,
                    text.secPoint.y - text.basePoint.y)
                if span.isFinite, span > 0 {
                    xdata["dxf.textFitWidth"] = .double(span)
                }
            }
            xdata["dxf.textWidthScale"] = .double(text.widthScale)
            xdata["dxf.textOblique"] = .double(text.oblique)
            if text.eType != .mTEXT {
                xdata["dxf.textWidthScaleOverride"] = .int(
                    1)  // absent group 41 defaults to 1.0 (DXF spec), never the style width factor
                xdata["dxf.textObliqueOverride"] = .int(
                    1)  // absent group 51 defaults to 0 (DXF spec), never the style oblique angle
            }
            xdata["dxf.textGenerationFlags"] = .int(text.textGen)
            if text.eType == .mTEXT {
                xdata["dxf.mtextRaw"] = .string(text.text)
                xdata["dxf.mtextWidth"] = .double(text.widthScale)
                var formatted = MTEXTFormatter.parse(
                    text.text,
                    defaultFont: text.style.isEmpty ? "STANDARD" : text.style,
                    defaultHeight: text.height > 0 ? text.height : 2.5)
                if let mtext = text as? DXFMTextEntity,
                   mtext.columnType == 1, mtext.columnFlow == 2,
                   mtext.columnAlign == 2 {
                    // AutoCAD distributes these paragraphs across the reference
                    // width (text.dxf 534/646 "Xxp     pxX"); paragraph
                    // alignment 4 (distributed) reproduces that layout while
                    // the entity anchor stays top-left.
                    for i in formatted.paragraphs.indices {
                        formatted.paragraphs[i].alignment = 4
                    }
                }
                if let data = try? JSONEncoder().encode(formatted),
                   let json = String(data: data, encoding: .utf8) {
                    xdata["dxf.formattedText"] = .string(json)
                }
                if let mtext = text as? DXFMTextEntity {
                    xdata["dxf.mtextLineSpacing"] = .double(mtext.interlin)
                    xdata["dxf.mtextLineSpacingStyle"] = .int(mtext.lineSpacingStyle)
                    xdata["dxf.mtextDirection"] = .int(mtext.direction)
                }
            }
        }

        if let text = entity as? DXFTextEntity,
           text.eType == .aTTRIB || text.eType == .aTTDEF {
            xdata["dxf.attributeType"] = .string(
                text.eType == .aTTRIB ? "ATTRIB" : "ATTDEF")
            xdata["dxf.attributeFlags"] = .int(text.attributeFlags)
            if !text.attributeTag.isEmpty {
                xdata["dxf.attributeTag"] = .string(text.attributeTag)
            }
        }

        // FIELD expressions ride XDATA under our APPID (see
        // DXFWriterBridge.appendFieldXData); restore them so reimported
        // fields keep refreshing instead of going static.
        // Group membership rides the same way (DXFWriterBridge
        // .appendGroupXData); staged here under `CADGroup.stagingPrefix`
        // and rebuilt into `DXFImportResult.groups` at assembly, so the
        // staging keys never persist in entity xdata.
        var fieldActive = false
        var groupActive = false
        for pair in entity.extendedData {
            if pair.code == 1001 {
                let appID = pair.value as? String
                fieldActive = appID?.caseInsensitiveCompare(
                    FieldEval.dxfAppID) == .orderedSame
                groupActive = appID?.caseInsensitiveCompare(
                    CADGroup.dxfAppID) == .orderedSame
                continue
            }
            if fieldActive, pair.code == 1000,
               let expr = pair.value as? String, !expr.isEmpty {
                xdata[FieldEval.exprKey] = .string(expr)
                fieldActive = false
            }
            if groupActive, pair.code == 1000,
               let name = pair.value as? String, !name.isEmpty {
                xdata["\(CADGroup.stagingPrefix)\(name)"] = .bool(true)
                groupActive = false
            }
        }

        // IMAGE brightness/contrast/fade (281/282/283) ride instance
        // xdata; stored only when non-default, like the writer emits.
        if let img = entity as? DXFImageEntity {
            var adjust = CADImageAdjust()
            adjust.brightness = img.brightness
            adjust.contrast = img.contrast
            adjust.fade = img.fade
            if !adjust.isDefault,
               let data = try? JSONEncoder().encode(adjust),
               let json = String(data: data, encoding: .utf8) {
                xdata[CADImageAdjustMetadata.key] = .string(json)
            }
        }

        if let mtext = entity as? DXFMTextEntity,
           (mtext.backgroundFillFlags & 1) != 0 {
            xdata["dxf.mtextBackgroundScale"] = .double(max(1.0, mtext.backgroundScale))
            let usesViewportColor = (mtext.backgroundFillFlags & 2) != 0
            xdata["dxf.mtextBackgroundUsesViewportColor"] = .int(usesViewportColor ? 1 : 0)
            if !usesViewportColor {
                let background = DXFColorTable.aciToRGBA(
                    Int32(mtext.backgroundColor),
                    color24: Int32(mtext.backgroundColor24))
                xdata["dxf.mtextBackgroundColor"] = .string(String(
                    format: "#%02X%02X%02X", background.r, background.g, background.b))
                if let opacity = DXFColorTable.explicitTransparencyToOpacity(
                    Int32(mtext.backgroundTransparency)) {
                    xdata["dxf.mtextBackgroundOpacity"] = .double(opacity)
                }
            }
        }
        for (key, value) in DXFEntityConverter.hatchXData(from: entity) {
            xdata[key] = value
        }
        for (key, value) in revisionCloudXData(from: entity) {
            xdata[key] = value
        }
        return xdata
    }

    private static func isNonconstantAttributeDefinition(
        _ xdata: [String: XDataValue]
    ) -> Bool {
        guard case .string(let type) = xdata["dxf.attributeType"],
              type.caseInsensitiveCompare("ATTDEF") == .orderedSame else {
            return false
        }
        let flags: Int
        if case .int(let value) = xdata["dxf.attributeFlags"] {
            flags = value
        } else {
            flags = 0
        }
        return (flags & 2) == 0
    }

    private static func shouldRenderAttributeEntity(
        _ entity: DXFEntity
    ) -> Bool {
        guard entity.visible else { return false }
        guard let text = entity as? DXFTextEntity else { return true }

        let invisibleFlag = 1
        switch text.eType {
        case .aTTRIB:
            return text.visible
                && (text.attributeFlags & invisibleFlag) == 0
                && !text.text.isEmpty
        case .aTTDEF:
            guard text.visible, (text.attributeFlags & invisibleFlag) == 0 else {
                return false
            }
            return !text.text.isEmpty || !text.attributeTag.isEmpty
        default:
            return true
        }
    }

    private static func normalizedStandaloneTextGeometry(
        _ primitives: [CADPrimitive]
    ) -> (geometry: [CADPrimitive], transform: Transform3D) {
        guard primitives.count == 1,
              case .text(
                let position, let text, let height, let rotation, let style,
                let alignH, let alignV, let mtextWidth, let color
              ) = primitives[0]
        else {
            return (primitives, .identity)
        }

        var transform = Transform3D.translated(by: position)
        if abs(rotation) > 1e-12 {
            transform = transform.multiplying(by: .rotated(by: rotation))
        }

        let localText = CADPrimitive.text(
            position: .zero,
            text: text,
            height: height,
            rotation: 0,
            style: style,
            alignH: alignH,
            alignV: alignV,
            mtextWidth: mtextWidth,
            color: color)
        return ([localText], transform)
    }

    /// Extracts ATTDEF definitions from a block's raw DXF members.
    /// Placement mirrors the bake path exactly: each definition reuses the
    /// converted `.text` primitive so Y-flip, rotation, and alignment match
    /// what the renderer drew before linkage existed. Definitions are
    /// extracted regardless of the invisible flag (ATTSYNC still manages
    /// invisible tags); rendering skips them later.
    private static func attributeDefinitions(
        in block: DXFBlockEntity, base: Vector3
    ) -> [CADAttributeDefinition] {
        var defs: [CADAttributeDefinition] = []
        for entity in block.entities {
            guard let attdef = entity as? DXFTextEntity,
                  attdef.eType == .aTTDEF,
                  !attdef.attributeTag.isEmpty else { continue }
            defs.append(attributeDefinition(from: attdef, base: base))
        }
        return defs
    }

    private static func attributeDefinition(
        from attdef: DXFTextEntity, base: Vector3
    ) -> CADAttributeDefinition {
        var position = Vector3(
            x: attdef.basePoint.x - base.x, y: -attdef.basePoint.y - base.y, z: attdef.basePoint.z - base.z)
        var height = attdef.height > 0 ? attdef.height : 2.5
        var rotation = -attdef.angle_p * .pi / 180.0
        var style: String? = attdef.style.isEmpty ? nil : attdef.style
        var alignH = attdef.alignH
        var alignV = attdef.alignV
        let defaultValue = DXFEntityConverter.cleanTextFormatting(
            attdef.text, entityType: .aTTDEF)
        let primitives = DXFEntityConverter.convertEntityToPrimitives(
            attdef,
            bylayerColor: nil,
            showAttributeDefinitionTagWhenEmpty: true)
        if let first = primitives.first,
           case .text(
            let pos, let cleaned, let h, let rot, let st, let ah, let av, _, _
           ) = first {
            position = Vector3(x: pos.x - base.x, y: pos.y - base.y, z: pos.z - base.z)
            if h > 0 { height = h }
            rotation = rot
            style = st
            alignH = ah
            alignV = av
            _ = cleaned // display tag stays in geometry; defaultValue keeps group-1 value
        }
        return CADAttributeDefinition(
            tag: attdef.attributeTag,
            prompt: attdef.attributePrompt,
            defaultValue: defaultValue,
            position: position,
            height: height,
            rotation: rotation,
            style: style,
            alignH: alignH,
            alignV: alignV,
            flags: attdef.attributeFlags,
            generationFlags: attdef.textGen,
            layerName: attdef.layer.isEmpty ? nil : attdef.layer)
    }

    /// Collects an INSERT's ATTRIBs as per-tag values. Placement overrides
    /// are recorded only when the ATTRIB was moved off its definition (the
    /// ATTSYNC-normalized state stays override-free); orphaned tags keep
    /// their full placement so no imported content is lost.
    private static func attributeValues(
        from insert: DXFInsertEntity,
        block: CADBlock
    ) -> [String: CADAttributeValue] {
        let isArray = max(1, insert.colCount) > 1 || max(1, insert.rowCount) > 1
        let mirrored = insert.haveExtrusion && insert.extrusion.z < 0
        let entityRotation = mirrored ? insert.angle + .pi : -insert.angle
        let sx = insert.xScale == 0 ? 1.0 : insert.xScale
        let sy = insert.yScale == 0 ? 1.0 : insert.yScale
        let heightDivisor = max(abs(sx), abs(sy), 1e-12)
        // Real-world blocks repeat a tag (later ATTDEF shadows the
        // earlier one, matching the ATTRIB loop's last-wins below); a
        // trapping unique-keys build turned that into an import crash.
        let defsByKey = Dictionary(
            block.attributeDefinitions.map { ($0.key, $0) },
            uniquingKeysWith: { _, last in last })
        var values: [String: CADAttributeValue] = [:]
        for attribute in insert.attributes {
            let tag = attribute.attributeTag.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { continue }
            let key = tag.uppercased()
            var placed = CADAttributeValue(value: DXFEntityConverter.cleanTextFormatting(
                attribute.text, entityType: .aTTRIB))
            let primitives = DXFEntityConverter.convertEntityToPrimitives(
                attribute, bylayerColor: nil)
            if let first = primitives.first,
               case .text(
                let pos, let cleaned, let h, let rot, _, _, _, _, _
               ) = first {
                placed.value = cleaned
                if !isArray && !mirrored {
                    let local = Self.insertTransform(insert).inverse().transformPoint(pos)
                    if let def = defsByKey[key] {
                        if abs(local.x - def.position.x) > 1e-6
                            || abs(local.y - def.position.y) > 1e-6
                            || abs(local.z - def.position.z) > 1e-6 {
                            placed.position = local
                        }
                        if abs(h / heightDivisor - def.height) > 1e-6 {
                            placed.height = h / heightDivisor
                        }
                        var delta = rot - entityRotation - def.rotation
                        while delta > .pi { delta -= 2 * .pi }
                        while delta < -.pi { delta += 2 * .pi }
                        if abs(delta) > 1e-6 {
                            placed.rotation = rot - entityRotation
                        }
                    } else {
                        placed.position = local
                        placed.height = h / heightDivisor
                        placed.rotation = rot - entityRotation
                    }
                } else if defsByKey[key] == nil {
                    placed.height = h > 0 ? h : nil
                }
            }
            placed.generationFlags = attribute.textGen
            values[key] = placed
        }
        return values
    }

    private static func primitiveStyle(from entity: DXFEntity) -> CADPrimitiveStyle {
        let explicitColor: ColorRGBA?
        if entity.color24 >= 0 || (entity.color > 0 && entity.color < 256) {
            explicitColor = DXFColorTable.aciToRGBA(entity.color, color24: entity.color24)
        } else {
            explicitColor = nil
        }

        let rawLineType = entity.lineType.trimmingCharacters(in: .whitespacesAndNewlines)
        let lineType = rawLineType.isEmpty ? "BYLAYER" : rawLineType

        let explicitLineWeight: Double?
        if entity.lWeight.dxfInt >= 0 {
            explicitLineWeight = DXFColorTable.lineWeightToMM(Double(entity.lWeight.dxfInt))
        } else {
            explicitLineWeight = nil
        }

        let geomWidth = Self.polylineDisplayWidth(from: entity)

        var textBackgroundScale: Double?
        var textBackgroundColor: ColorRGBA?
        var textBackgroundUsesViewportColor = false
        if let mtext = entity as? DXFMTextEntity,
           (mtext.backgroundFillFlags & 1) != 0 {
            textBackgroundScale = max(1.0, mtext.backgroundScale)
            textBackgroundUsesViewportColor = (mtext.backgroundFillFlags & 2) != 0
            if !textBackgroundUsesViewportColor {
                var background = DXFColorTable.aciToRGBA(
                    Int32(mtext.backgroundColor),
                    color24: Int32(mtext.backgroundColor24))
                if let opacity = DXFColorTable.explicitTransparencyToOpacity(
                    Int32(mtext.backgroundTransparency)) {
                    background = ColorRGBA(
                        r: background.r,
                        g: background.g,
                        b: background.b,
                        a: UInt8(min(255.0, Double(background.a) * opacity)))
                }
                textBackgroundColor = background
            }
        }

        return CADPrimitiveStyle(
            layerName: entity.layer.isEmpty ? "0" : entity.layer,
            color: explicitColor,
            isColorByBlock: entity.color == 0,
            lineType: lineType,
            isLineTypeByBlock: lineType.uppercased() == "BYBLOCK",
            lineWeight: explicitLineWeight,
            isLineWeightByBlock: entity.lWeight == .byBlock,
            lineTypeScale: entity.ltypeScale > 0 ? entity.ltypeScale : nil,
            geomWidth: geomWidth,
            opacity: DXFColorTable.explicitTransparencyToOpacity(entity.transparency),
            plotStyleHandle: entity.plotStyleHandle == 0
                ? nil
                : String(entity.plotStyleHandle, radix: 16).uppercased(),
            textBackgroundScale: textBackgroundScale,
            textBackgroundColor: textBackgroundColor,
            textBackgroundUsesViewportColor: textBackgroundUsesViewportColor)
    }

    /// Resolve a DXF group-390 plot-style handle through the drawing's
    /// `ACAD_PLOTSTYLENAME` dictionary (`"Style 1"` etc.). Explicit XDATA
    /// `PLOTSTYLE:` names win; zero or unknown handles fall back to "Normal".
    /// Layers and entities without a style resolve to "Normal" (ByLayer for
    /// entities, object color for the monochrome-style "Normal" pen).
    static func plotStyleName(
        xdataName: String,
        handle: UInt32,
        dictionaryNameByHandle: [UInt32: String]
    ) -> String {
        let trimmed = xdataName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if handle != 0,
           let name = dictionaryNameByHandle[handle],
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return "Normal"
    }

    /// Stamp resolved plot-style names onto converted entities carrying an
    /// explicit `dxf.plotStyleHandle`. The name rides both the property and
    /// `dxf.plotStyleName` xdata so EAB round-trips (xdata persists) keep
    /// working after the drawing's dictionary is gone.
    static func applyPlotStyleNames(
        to entities: inout [CADEntity],
        dictionaryNameByHandle: [UInt32: String]
    ) {
        for index in entities.indices {
            guard case .string(let hex)? = entities[index].xdata["dxf.plotStyleHandle"],
                  let handle = UInt32(hex, radix: 16), handle != 0,
                  let name = dictionaryNameByHandle[handle],
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            // The name rides xdata (which EAB persists), so render/plot
            // paths keep working after the drawing's dictionary is gone.
            entities[index].xdata["dxf.plotStyleName"] = .string(name)
        }
    }

    private static func polylineDisplayWidth(from entity: DXFEntity) -> Double? {
        if let lw = entity as? DXFLWPolylineEntity {
            let vertexWidth = lw.vertices.reduce(0.0) { current, vertex in
                max(current, max(abs(vertex.startWidth), abs(vertex.endWidth)))
            }
            let width = max(abs(lw.width), vertexWidth)
            return width > 0 ? width : nil
        }

        if let poly = entity as? DXFPolylineEntity {
            let vertexWidth = poly.vertices.reduce(0.0) { current, vertex in
                max(current, max(abs(vertex.startWidth), abs(vertex.endWidth)))
            }
            let defaultWidth = max(abs(poly.defStartWidth), abs(poly.defEndWidth))
            let width = max(defaultWidth, vertexWidth)
            return width > 0 ? width : nil
        }

        return nil
    }

    private static func resolveAssociativeHatchBoundaries(
        in entities: [DXFEntity],
        sourceEntityByHandle: [UInt32: DXFEntity]
    ) {
        for entity in entities {
            guard let hatch = entity as? DXFHatchEntity,
                  hatch.associative != 0 else { continue }

            for loop in hatch.loops where !loop.sourceBoundaryHandles.isEmpty {
                let resolved = loop.sourceBoundaryHandles.compactMap {
                    sourceEntityByHandle[$0]
                }
                guard resolved.count == loop.sourceBoundaryHandles.count,
                      resolved.allSatisfy(isSupportedHatchBoundarySource) else { continue }

                let sourceHasAnalyticCurve = resolved.contains {
                    $0 is DXFEllipseEntity
                        || $0 is DXFSplineEntity
                        || $0 is DXFArcEntity
                        || $0 is DXFCircleEntity
                }
                let storedBoundaryIsLinearized = loop.entities.isEmpty
                    || loop.entities.allSatisfy {
                        $0 is DXFLWPolylineEntity || $0 is DXFPolylineEntity
                    }

                if sourceHasAnalyticCurve && storedBoundaryIsLinearized {
                    loop.sourceBoundaryEntities = resolved
                }
            }
        }
    }

    private static func resolveRegionBoundaries(
        in entities: [DXFEntity],
        sourceEntityByHandle: [UInt32: DXFEntity]
    ) {
        var assignedRegions = Set<ObjectIdentifier>()

        for entity in entities {
            guard let hatch = entity as? DXFHatchEntity else { continue }
            let sourceHandles = Set(hatch.loops.flatMap(\.sourceBoundaryHandles))

            for handle in sourceHandles {
                guard let region = sourceEntityByHandle[handle] as? DXFRegionEntity else {
                    continue
                }
                guard region.boundaryLoops.isEmpty else { continue }
                let loops = hatch.loops.compactMap { loop -> [DXFEntity]? in
                    guard loop.sourceBoundaryHandles.contains(handle),
                          !loop.entities.isEmpty else { return nil }
                    return loop.entities
                }
                guard !loops.isEmpty else { continue }

                let identifier = ObjectIdentifier(region)
                guard assignedRegions.insert(identifier).inserted else { continue }
                region.boundaryLoops = loops
            }
        }
    }

    private static func isSupportedHatchBoundarySource(_ entity: DXFEntity) -> Bool {
        entity is DXFLineEntity
            || entity is DXFArcEntity
            || entity is DXFCircleEntity
            || entity is DXFEllipseEntity
            || entity is DXFSplineEntity
            || entity is DXFLWPolylineEntity
            || entity is DXFPolylineEntity
    }

    // Internal: shared with the native DWG builder's DIMSTYLE decode.
    static func convertDimensionStyles(
        _ source: [DXFDimstyleEntry],
        blockNameByHandle: [UInt32: String],
        textStyleNameByHandle: [UInt32: String]
    ) -> [String: CADDimensionStyle] {
        var result: [String: CADDimensionStyle] = [:]

        for dimstyle in source where !dimstyle.name.isEmpty {
            var style = CADDimensionStyle()
            let scale = dimstyle.dimscale == 0 ? 1.0 : abs(dimstyle.dimscale)

            // Store RAW values with the DIMSCALE factor separate (Phase 2.1):
            // geometry call sites consume style.scaled(), which reproduces
            // the exact fold below, while the table round-trips the raw
            // DIMASZ/DIMTXT/... values alongside DIMSCALE.
            style.name = dimstyle.name
            style.overallScale = scale
            style.arrowSize = max(0, dimstyle.dimasz)
            style.textHeight = max(0, dimstyle.dimtxt)
            style.textOffset = abs(dimstyle.dimgap)
            style.extensionLineOffset = max(0, dimstyle.dimexo)
            style.extensionLineExtend = max(0, dimstyle.dimexe)
            style.dimLineOffset = max(0, dimstyle.dimdli)
            style.tickSize = max(0, dimstyle.dimtsz)
            style.unitsFormat = DimUnitsFormat(rawValue: dimstyle.dimlunit) ?? .decimal
            style.unitsPrecision = max(0, dimstyle.dimdec)
            style.angleFormat = DimAngleFormat(rawValue: dimstyle.dimaunit) ?? .decimalDegrees
            style.anglePrecision = max(0, dimstyle.dimadec)
            style.linearScaleFactor = dimstyle.dimlfac
            style.zeroSuppression = dimstyle.dimzin
            style.suppressFirstExtension = dimstyle.dimse1 != 0
            style.suppressSecondExtension = dimstyle.dimse2 != 0
            style.suppressFirstDimLine = dimstyle.dimsd1 != 0
            style.suppressSecondDimLine = dimstyle.dimsd2 != 0

            if let textStyle = textStyleNameByHandle[dimstyle.dimtxstyHandle] {
                style.textStyle = textStyle
            } else if !dimstyle.dimtxsty.isEmpty {
                style.textStyle = dimstyle.dimtxsty
            }

            if let markerRange = dimstyle.dimpost.range(of: "<>") {
                let prefix = String(dimstyle.dimpost[..<markerRange.lowerBound])
                let suffix = String(dimstyle.dimpost[markerRange.upperBound...])
                style.dimensionPrefix = prefix.isEmpty ? nil : prefix
                style.dimensionSuffix = suffix.isEmpty ? nil : suffix
            } else if !dimstyle.dimpost.isEmpty {
                style.dimensionSuffix = dimstyle.dimpost
            }

            let generalArrowName = blockNameByHandle[dimstyle.dimblkHandle] ?? dimstyle.dimblk
            let firstArrowName: String
            let secondArrowName: String
            if dimstyle.dimsah != 0 {
                firstArrowName = blockNameByHandle[dimstyle.dimblk1Handle] ?? dimstyle.dimblk1
                secondArrowName = blockNameByHandle[dimstyle.dimblk2Handle] ?? dimstyle.dimblk2
            } else {
                firstArrowName = generalArrowName
                secondArrowName = generalArrowName
            }

            if style.tickSize > 0 {
                style.firstArrowhead = .architecturalTick
                style.secondArrowhead = .architecturalTick
            } else {
                style.firstArrowhead = CADDimensionArrowhead.fromDXFBlockName(firstArrowName)
                style.secondArrowhead = CADDimensionArrowhead.fromDXFBlockName(secondArrowName)
            }
            style.firstArrowBlockName = firstArrowName.isEmpty ? nil : firstArrowName
            style.secondArrowBlockName = secondArrowName.isEmpty ? nil : secondArrowName
            result[dimstyle.name] = style
        }

        // Fallback only when no case-variant exists: injecting "STANDARD"
        // alongside a file "Standard" would fork the table (Phase 2.1).
        if !result.keys.contains(where: {
            $0.caseInsensitiveCompare("Standard") == .orderedSame
        }) {
            result["STANDARD"] = .default
        }
        return result
    }

    /// Maps DXF group 52 (degrees) to the session obliquing angle (radians
    /// from the dimension-line direction). Absent (0) and explicit-normal
    /// (90) both mean perpendicular, so both map to nil; anything else is
    /// negated for the engine's Y-down space, mirroring text rotation.
    static func dimensionObliqueAngle(_ degrees: Double) -> Double? {
        guard degrees != 0, abs(degrees - 90) > 1e-9 else { return nil }
        return -degrees * .pi / 180.0
    }

    private static func dimensionMetadata(from dimension: DXFDimensionEntity) -> CADDimensionMetadata? {
        let baseType = dimension.type & 0x0F
        let type: CADDimensionType
        switch baseType {
        case 0: type = .linearOrRotated
        case 1: type = .aligned
        case 2: type = .angular
        case 3: type = .diameter
        case 4: type = .radius
        case 5: type = .angular3Point
        case 6: type = .ordinate
        case 8: type = .arcLength
        default: return nil
        }

        let definition = cadPoint(dimension.defPoint)
        let point13 = cadPoint(dimension.def1)
        let point14 = cadPoint(dimension.def2)
        let point15 = cadPoint(dimension.circlePoint)
        let point16 = cadPoint(dimension.arcPoint)
        let textMidpoint = cadPoint(dimension.textPoint, extrusion: dimension.extPoint)
        let rotation: Double
        if type == .aligned {
            rotation = atan2(point14.y - point13.y, point14.x - point13.x)
        } else {
            rotation = -dimension.angle_p * .pi / 180.0
        }

        let measurement: Double
        if dimension.measurement.isFinite {
            measurement = dimension.measurement
        } else {
            measurement = fallbackDimensionMeasurement(
                type: type,
                definition: definition,
                point13: point13,
                point14: point14,
                point15: point15,
                rotation: rotation)
        }

        let text = dimension.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let textOverride = text.isEmpty || text == "<>" ? nil : dimension.text
        let flags = (dimension.type & ~0x0F) & ~32
        let styleName = dimension.style.isEmpty ? "STANDARD" : dimension.style
        let obliqueAngle = dimensionObliqueAngle(dimension.oblique)

        switch type {
        case .linearOrRotated, .aligned:
            return CADDimensionMetadata(
                styleName: styleName,
                type: type,
                measurement: measurement,
                defPoint: definition,
                defPoint2: point13,
                defPoint3: point14,
                textMidpoint: textMidpoint,
                textOverride: textOverride,
                rotationAngle: rotation,
                textRotationAngle: dimension.hasTextRotation
                    ? -dimension.rot * .pi / 180.0
                    : nil,
                obliqueAngle: obliqueAngle,
                flags: flags)

        case .angular:
            let center = lineIntersection(point13, point14, point15, point16) ?? point15
            return CADDimensionMetadata(
                styleName: styleName,
                type: type,
                measurement: measurement,
                defPoint: definition,
                defPoint2: point14,
                defPoint3: point16,
                defPoint4: center,
                textMidpoint: textMidpoint,
                textOverride: textOverride,
                rotationAngle: rotation,
                textRotationAngle: dimension.hasTextRotation
                    ? -dimension.rot * .pi / 180.0
                    : nil,
                obliqueAngle: obliqueAngle,
                flags: flags)

        case .angular3Point:
            return CADDimensionMetadata(
                styleName: styleName,
                type: type,
                measurement: measurement,
                defPoint: definition,
                defPoint2: point13,
                defPoint3: point14,
                defPoint4: point15,
                textMidpoint: textMidpoint,
                textOverride: textOverride,
                rotationAngle: rotation,
                textRotationAngle: dimension.hasTextRotation
                    ? -dimension.rot * .pi / 180.0
                    : nil,
                obliqueAngle: obliqueAngle,
                flags: flags)

        case .diameter:
            return CADDimensionMetadata(
                styleName: styleName,
                type: type,
                measurement: measurement,
                defPoint: definition,
                defPoint2: point15,
                textMidpoint: textMidpoint,
                textOverride: textOverride,
                rotationAngle: rotation,
                textRotationAngle: dimension.hasTextRotation
                    ? -dimension.rot * .pi / 180.0
                    : nil,
                obliqueAngle: obliqueAngle,
                flags: flags)

        case .radius:
            return CADDimensionMetadata(
                styleName: styleName,
                type: type,
                measurement: measurement,
                defPoint: point15,
                defPoint2: definition,
                textMidpoint: textMidpoint,
                textOverride: textOverride,
                rotationAngle: rotation,
                textRotationAngle: dimension.hasTextRotation
                    ? -dimension.rot * .pi / 180.0
                    : nil,
                obliqueAngle: obliqueAngle,
                flags: flags)

        case .ordinate:
            return CADDimensionMetadata(
                styleName: styleName,
                type: type,
                measurement: measurement,
                defPoint: definition,
                defPoint2: point13,
                defPoint3: point14,
                textMidpoint: textMidpoint,
                textOverride: textOverride,
                rotationAngle: rotation,
                textRotationAngle: dimension.hasTextRotation
                    ? -dimension.rot * .pi / 180.0
                    : nil,
                obliqueAngle: obliqueAngle,
                flags: flags)

        case .arcLength:
            return CADDimensionMetadata(
                styleName: styleName,
                type: type,
                measurement: measurement,
                defPoint: definition,
                defPoint2: point13,
                defPoint3: point14,
                defPoint4: point15,
                defPoint5: point16,
                textMidpoint: textMidpoint,
                textOverride: textOverride,
                rotationAngle: rotation,
                textRotationAngle: dimension.hasTextRotation
                    ? -dimension.rot * .pi / 180.0
                    : nil,
                obliqueAngle: obliqueAngle,
                flags: flags)

        case .jogged:
            return nil
        }
    }

    private static func preservingCachedDimensionText(
        _ metadata: CADDimensionMetadata?,
        block: CADBlock,
        dimensionStyles: [String: CADDimensionStyle]
    ) -> CADDimensionMetadata? {
        guard var metadata else { return nil }

        for (primitiveIndex, primitive) in block.geometry.enumerated() {
            guard case .text(
                let position, _, let height, let rotation, let textStyle,
                _, _, _, _
            ) = primitive else { continue }

            metadata.textMidpoint = position
            metadata.textRotationAngle = rotation

            // Bake the table style fully (stored tables keep raw values now)
            // so the override matches the old folded representation, then
            // overwrite with the cached file-scaled text.
            var style = (metadata.styleOverrides
                ?? dimensionStyles[metadata.styleName]
                ?? CADDimensionStyle.default).scaled()
            style.textHeight = height
            style.textStyle = textStyle
            if let primitiveStyle = block.primitiveStyles[primitiveIndex],
               primitiveStyle.textBackgroundScale != nil {
                style.textBackgroundScale = primitiveStyle.textBackgroundScale
                style.textBackgroundColor = primitiveStyle.textBackgroundColor
                style.textBackgroundUsesViewportColor =
                    primitiveStyle.textBackgroundUsesViewportColor
            }
            metadata.styleOverrides = style
            break
        }

        return metadata
    }

    /// Procedural replacement for a nested DIMENSION whose cached anonymous-block
    /// content is stale, or nil when the cached content is trustworthy and
    /// should keep baking verbatim.
    ///
    /// A healthy nested display block is authored in the containing block's
    /// frame, so it always overlaps the dimension's own definition points.
    /// Content far from every definition point is stale (associative
    /// dimensions regenerate on load; converters may preserve pre-regen
    /// absolute coordinates), and baking it verbatim double-transforms it at
    /// each INSERT — exploding the world bounds and the initial zoom-extents.
    /// Stale content is rebuilt with the same procedural generator every
    /// dimension edit uses, in the containing block's local frame.
    private static func regeneratedStaleNestedDimension(
        _ dimension: DXFDimensionEntity,
        placed: [StyledPrimitive],
        dimensionStyles: [String: CADDimensionStyle],
        globalLineTypeScale: Double
    ) -> [StyledPrimitive]? {
        guard var metadata = Self.dimensionMetadata(from: dimension),
              !placed.isEmpty else { return nil }
        var metaPoints = [metadata.defPoint, metadata.defPoint2, metadata.textMidpoint]
        if let p = metadata.defPoint3 { metaPoints.append(p) }
        if let p = metadata.defPoint4 { metaPoints.append(p) }
        if let p = metadata.defPoint5 { metaPoints.append(p) }
        guard metaPoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return nil }
        let metaBox = BoundingBox3D(from: metaPoints)
        let contentBox = CADBlock.computeBoundingBox(from: placed.map(\.primitive))
        let contentFinite = [contentBox.min.x, contentBox.min.y, contentBox.max.x, contentBox.max.y]
            .allSatisfy { $0.isFinite }
        if contentFinite {
            let dx = max(metaBox.min.x - contentBox.max.x, contentBox.min.x - metaBox.max.x, 0)
            let dy = max(metaBox.min.y - contentBox.max.y, contentBox.min.y - metaBox.max.y, 0)
            let gap = hypot(dx, dy)
            let metaSize = metaBox.size
            let contentSize = contentBox.size
            let scale = max(hypot(metaSize.x, metaSize.y), hypot(contentSize.x, contentSize.y), 1e-9)
            // Healthy pictures always touch the definition points; stale
            // ones sit thousands of picture-diameters away.
            guard gap > 25 * scale else { return nil }
        }

        var rawStyle = metadata.styleOverrides
            ?? dimensionStyles.first {
                $0.key.caseInsensitiveCompare(metadata.styleName) == .orderedSame
            }?.value
            ?? CADDimensionStyle.default
        let dstyle = dstyleOverrides(from: dimension.extendedData)
        if let scale = dstyle.dimScale, scale > 0 { rawStyle.overallScale = scale }
        if let arrow = dstyle.arrowSize, arrow >= 0 { rawStyle.arrowSize = arrow }
        if let tick = dstyle.tickSize, tick >= 0 { rawStyle.tickSize = tick }
        if let offset = dstyle.textOffset, offset >= 0 { rawStyle.textOffset = offset }
        if let firstBlock = dstyle.dimBlk1 ?? dstyle.dimBlk {
            rawStyle.firstArrowBlockName = firstBlock.isEmpty ? nil : firstBlock
            rawStyle.firstArrowhead = CADDimensionArrowhead.fromDXFBlockName(firstBlock)
        }
        if let secondBlock = dstyle.dimBlk2 ?? dstyle.dimBlk {
            rawStyle.secondArrowBlockName = secondBlock.isEmpty ? nil : secondBlock
            rawStyle.secondArrowhead = CADDimensionArrowhead.fromDXFBlockName(secondBlock)
        }
        var style = rawStyle.scaled()
        // Keep the file's text size/face (placement-independent), mirroring
        // preservingCachedDimensionText without adopting stale positions.
        for item in placed {
            guard case .text(_, _, let height, let rotation, let textStyle, _, _, _, _) = item.primitive else { continue }
            style.textHeight = height
            style.textStyle = textStyle
            if metadata.textRotationAngle == nil { metadata.textRotationAngle = rotation }
            if let backgroundScale = item.style?.textBackgroundScale {
                style.textBackgroundScale = backgroundScale
                style.textBackgroundColor = item.style?.textBackgroundColor
                style.textBackgroundUsesViewportColor =
                    item.style?.textBackgroundUsesViewportColor ?? false
            }
            break
        }

        let dimStyle = Self.primitiveStyle(from: dimension)
        let generated = DimensionPrimitives.generatePrimitives(
            for: metadata, style: style, color: .white)
        let backgroundStyles = DimensionPrimitives.primitiveStyles(
            for: generated, dimensionStyle: style)
        let dimXData = Self.entityStyleXData(
            from: dimension, globalLineTypeScale: globalLineTypeScale)
        return generated.enumerated().map { index, primitive in
            StyledPrimitive(
                primitive: Self.withReplacedPrimitiveColor(primitive, dimStyle.color),
                style: backgroundStyles[index] ?? dimStyle,
                xdata: dimXData)
        }
    }

    /// Returns `primitive` with its color payload set to `color`
    /// (nil = BYLAYER, resolved via the primitive style's layer).
    private static func withReplacedPrimitiveColor(_ primitive: CADPrimitive, _ color: ColorRGBA?) -> CADPrimitive {
        switch primitive {
        case let .point(position, _): return .point(position: position, color: color)
        case let .line(start, end, _): return .line(start: start, end: end, color: color)
        case let .rect(origin, size, _): return .rect(origin: origin, size: size, color: color)
        case let .fillRect(origin, size, _): return .fillRect(origin: origin, size: size, color: color)
        case let .polygon(points, _): return .polygon(points: points, color: color)
        case let .polyline(path, _): return .polyline(path: path, color: color)
        case let .fillPolygon(points, _): return .fillPolygon(points: points, color: color)
        case let .fillComplexPolygon(outer, holes, _):
            return .fillComplexPolygon(outer: outer, holes: holes, color: color)
        case let .gradient(outer, holes, name, angle, color1, color2):
            return .gradient(outer: outer, holes: holes, gradientName: name, angle: angle, color1: color1, color2: color2)
        case let .circle(center, radius, _):
            return .circle(center: center, radius: radius, color: color)
        case let .arc(center, radius, startAngle, endAngle, _):
            return .arc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, color: color)
        case let .spline(controlPoints, knots, degree, weights, _):
            return .spline(controlPoints: controlPoints, knots: knots, degree: degree, weights: weights, color: color)
        case let .penStroke(vertices, baseLineWeight, _):
            return .penStroke(vertices: vertices, baseLineWeight: baseLineWeight, color: color)
        case let .text(position, text, height, rotation, styleName, alignH, alignV, mtextWidth, _):
            return .text(position: position, text: text, height: height, rotation: rotation,
                           style: styleName, alignH: alignH, alignV: alignV, mtextWidth: mtextWidth, color: color)
        case let .ellipse(center, majorAxis, minorRatio, _):
            return .ellipse(center: center, majorAxis: majorAxis, minorRatio: minorRatio, color: color)
        case let .hatch(boundary, pattern, scale, angle, _, background):
            return .hatch(boundary: boundary, pattern: pattern, scale: scale, angle: angle,
                          color: color, backgroundColor: background)
        case let .hatchPath(boundary, holes, pattern, scale, angle, _, background):
            return .hatchPath(boundary: boundary, holes: holes, pattern: pattern, scale: scale, angle: angle,
                              color: color, backgroundColor: background)
        case let .ray(start, direction, _): return .ray(start: start, direction: direction, color: color)
        case let .xline(point, direction, _): return .xline(point: point, direction: direction, color: color)
        case let .image(insertion, uAxis, vAxis, imageName, clipBoundary, _):
            return .image(insertion: insertion, uAxis: uAxis, vAxis: vAxis, imageName: imageName,
                          clipBoundary: clipBoundary, tint: color)
        case let .table(data, origin, _): return .table(data: data, origin: origin, color: color)
        }
    }

    private static func fallbackDimensionMeasurement(
        type: CADDimensionType,
        definition: Vector3,
        point13: Vector3,
        point14: Vector3,
        point15: Vector3,
        rotation: Double
    ) -> Double {
        switch type {
        case .linearOrRotated:
            let dir = Vector3(x: cos(rotation), y: sin(rotation), z: 0)
            return abs((point14.x - point13.x) * dir.x + (point14.y - point13.y) * dir.y)
        case .aligned:
            return hypot(point14.x - point13.x, point14.y - point13.y)
        case .diameter:
            return hypot(point15.x - definition.x, point15.y - definition.y)
        case .radius:
            return hypot(point15.x - definition.x, point15.y - definition.y)
        case .angular, .angular3Point:
            let a1 = atan2(point13.y - point15.y, point13.x - point15.x)
            let a2 = atan2(point14.y - point15.y, point14.x - point15.x)
            return abs(a2 - a1)
        default:
            return 0
        }
    }

    private static func lineIntersection(
        _ a1: Vector3,
        _ a2: Vector3,
        _ b1: Vector3,
        _ b2: Vector3
    ) -> Vector3? {
        let dax = a2.x - a1.x
        let day = a2.y - a1.y
        let dbx = b2.x - b1.x
        let dby = b2.y - b1.y
        let denominator = dax * dby - day * dbx
        guard abs(denominator) > 1e-12 else { return nil }
        let t = ((b1.x - a1.x) * dby - (b1.y - a1.y) * dbx) / denominator
        return Vector3(x: a1.x + dax * t, y: a1.y + day * t, z: a1.z)
    }

    private static func cadPoint(_ point: Vector3) -> Vector3 {
        Vector3(x: point.x, y: -point.y, z: point.z)
    }

    private static func cadPoint(_ point: Vector3, extrusion: Vector3?) -> Vector3 {
        guard let extrusion, !isDefaultExtrusion(extrusion) else { return cadPoint(point) }
        return cadPoint(ocsToWcs(point, extrusion: extrusion))
    }

    /// Resolve an INSERT's SPATIAL_FILTER (XCLIP) through its extension
    /// dictionary into block-local clip data (internal coordinates).
    /// Returns nil when the insert has no spatial filter. The standard
    /// filter takes precedence over the zephyr xdata clip (callers
    /// attach this last).
    private static func spatialFilterClipData(
        for insert: DXFInsertEntity, reader: DXFReader
    ) -> CADClipData? {
        // Extension dictionary handle from the {ACAD_XDICTIONARY} app block.
        var extDictHandle: UInt32 = 0
        for block in insert.appData {
            guard let first = block.first, first.code == 102,
                  (first.value as? String) == "ACAD_XDICTIONARY" else { continue }
            for pair in block where pair.code == 360 {
                if let hex = pair.value as? String {
                    extDictHandle = UInt32(hex, radix: 16) ?? 0
                }
            }
        }
        guard extDictHandle != 0,
              let filterDictHandle = reader.objectDictionaryEntries[extDictHandle]?["ACAD_FILTER"],
              let filterHandle = reader.objectDictionaryEntries[filterDictHandle]?["SPATIAL"],
              let filter = reader.spatialFilters[filterHandle],
              filter.pointsOCS.count >= 2 else { return nil }

        func toLocal(_ points: [Vector3]) -> [Vector3] {
            var pts = points
            if pts.count == 2 {
                let a = pts[0], b = pts[1]
                pts = [a, Vector3(x: b.x, y: a.y, z: a.z), b, Vector3(x: a.x, y: b.y, z: a.z)]
            }
            return pts.map { p in
                let q: Vector3
                if filter.inverseMatrix.count == 12 {
                    let m = filter.inverseMatrix
                    q = Vector3(
                        x: m[0] * p.x + m[3] * p.y + m[6] * p.z + m[9],
                        y: m[1] * p.x + m[4] * p.y + m[7] * p.z + m[10],
                        z: m[2] * p.x + m[5] * p.y + m[8] * p.z + m[11])
                } else {
                    q = p
                }
                // DXF Y-up to Zephyr internal (Y-negated) local space.
                return Vector3(x: q.x, y: -q.y, z: q.z)
            }
        }

        // Inverted clips carry the original boundary in an
        // ACAD_XREC_ROUNDTRIP XRECORD on the filter's own dictionary.
        // Best-effort: collect its 10/20 point groups.
        var isInverted = false
        var boundaryOCS = filter.pointsOCS
        if filter.extDictHandle != 0,
           let xrecordHandle = reader.objectDictionaryEntries[filter.extDictHandle]?["ACAD_XREC_ROUNDTRIP"],
           let groups = reader.xrecordGroups[xrecordHandle] {
            var points: [Vector3] = []
            var current: Vector3?
            for group in groups {
                if group.code == 10 {
                    if let c = current { points.append(c) }
                    current = Vector3(x: Double(group.value) ?? 0, y: 0, z: 0)
                } else if group.code == 20 {
                    current?.y = Double(group.value) ?? 0
                }
            }
            if let c = current { points.append(c) }
            if points.count >= 3 {
                boundaryOCS = points
                isInverted = true
            }
        }

        let boundary = toLocal(boundaryOCS)
        guard boundary.count >= 3 else { return nil }
        return CADClipData(
            boundary: boundary,
            isEnabled: filter.enabled,
            isInverted: isInverted,
            frontDepth: filter.frontDistance,
            backDepth: filter.backDistance)
    }

    private static func insertTransform(_ insert: DXFInsertEntity, column: Int = 0, row: Int = 0) -> Transform3D {
        let sx = insert.xScale == 0 ? 1.0 : insert.xScale
        let sy = insert.yScale == 0 ? 1.0 : insert.yScale
        let sz = insert.zScale == 0 ? 1.0 : insert.zScale
        let mirrored = insert.haveExtrusion && insert.extrusion.z < 0

        let insertion: Vector3
        let rotation: Double
        let scaleVector: Vector3

        if mirrored {
            insertion = Vector3(
                x: -insert.basePoint.x,
                y: -insert.basePoint.y,
                z: -insert.basePoint.z)
            rotation = insert.angle + .pi
            scaleVector = Vector3(x: sx, y: -sy, z: sz)
        } else {
            insertion = Self.cadPoint(
                insert.basePoint,
                extrusion: insert.haveExtrusion ? insert.extrusion : nil)
            rotation = -insert.angle
            scaleVector = Vector3(x: sx, y: sy, z: sz)
        }

        let translate = Transform3D.translated(by: insertion)
        let rotate = Transform3D.rotated(by: rotation)
        let arrayOffset = Transform3D.translated(by: Vector3(
            x: Double(column) * insert.colSpace,
            y: -Double(row) * insert.rowSpace,
            z: 0))
        let scale = Transform3D.scaled(by: scaleVector)
        // Rebase-at-import: definitions are stored (0,0)-based, so no base term.
        return translate
            .multiplying(by: rotate)
            .multiplying(by: arrayOffset)
            .multiplying(by: scale)
    }

    private static func isDefaultExtrusion(_ n: Vector3) -> Bool {
        abs(n.x) < 1e-12 && abs(n.y) < 1e-12 && abs(n.z - 1.0) < 1e-12
    }

    private static func ocsToWcs(_ point: Vector3, extrusion n: Vector3) -> Vector3 {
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

    private static func transformStyledPrimitives(
        _ values: [StyledPrimitive],
        by transform: Transform3D,
        nestedInsertStyle: CADPrimitiveStyle
    ) -> [StyledPrimitive] {
        let scale = transform.scale
        let planarWidthScale = max((abs(scale.x) + abs(scale.y)) * 0.5, 1e-12)

        return values.map { item in
            var style = item.style
            if style?.isColorByBlock == true {
                style?.color = nestedInsertStyle.color
                style?.isColorByBlock = nestedInsertStyle.isColorByBlock
                if style?.color == nil && !nestedInsertStyle.isColorByBlock {
                    style?.layerName = nestedInsertStyle.layerName
                }
            }
            if style?.isLineTypeByBlock == true {
                style?.lineType = nestedInsertStyle.lineType
                style?.isLineTypeByBlock = nestedInsertStyle.isLineTypeByBlock
                let nestedLineType = nestedInsertStyle.lineType?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .uppercased() ?? "BYLAYER"
                if !nestedInsertStyle.isLineTypeByBlock
                    && (nestedLineType.isEmpty || nestedLineType == "BYLAYER") {
                    style?.layerName = nestedInsertStyle.layerName
                }
            }
            if style?.isLineWeightByBlock == true {
                style?.lineWeight = nestedInsertStyle.lineWeight
                style?.isLineWeightByBlock = nestedInsertStyle.isLineWeightByBlock
                if style?.lineWeight == nil && !nestedInsertStyle.isLineWeightByBlock {
                    style?.layerName = nestedInsertStyle.layerName
                }
            }
            if let nestedScale = nestedInsertStyle.lineTypeScale {
                let currentScale = style?.lineTypeScale ?? 1.0
                style?.lineTypeScale = currentScale * nestedScale
            }
            if let nestedOpacity = nestedInsertStyle.opacity {
                let currentOpacity = style?.opacity ?? 1.0
                style?.opacity = currentOpacity * nestedOpacity
            }
            if let geomWidth = style?.geomWidth, geomWidth > 0 {
                style?.geomWidth = geomWidth * planarWidthScale
            }

            var xdata = transformedPrimitiveXData(item.xdata, by: transform)
            if case .double(let fitWidth)? = xdata["dxf.textFitWidth"], fitWidth > 0 {
                xdata["dxf.textFitWidth"] = .double(fitWidth * planarWidthScale)
            }
            if case .double(let width)? = xdata["dxf.polylineWidth"], width > 0 {
                xdata["dxf.polylineWidth"] = .double(width * planarWidthScale)
            }

            return StyledPrimitive(
                primitive: transformPrimitive(item.primitive, by: transform),
                style: style,
                xdata: xdata)
        }
    }

    private static func transformedPrimitiveXData(
        _ source: [String: XDataValue],
        by transform: Transform3D
    ) -> [String: XDataValue] {
        guard transform != .identity else { return source }
        var result = source
        result.removeValue(forKey: "dxf.hatchScale")
        result.removeValue(forKey: "dxf.hatchAngle")
        result.removeValue(forKey: "dxf.hatchPatternLines")
        return result
    }

    private static func transformPrimitive(_ primitive: CADPrimitive, by transform: Transform3D) -> CADPrimitive {
        func p(_ value: Vector3) -> Vector3 { transform.transformPoint(value) }
        func v(_ value: Vector3) -> Vector3 { transform.transformPoint(value) - transform.transformPoint(.zero) }
        func scalar(_ value: Double) -> Double {
            let s = transform.scale
            return value * (abs(s.x) + abs(s.y)) * 0.5
        }

        switch primitive {
        case .point(let position, let color):
            return .point(position: p(position), color: color)
        case .line(let start, let end, let color):
            return .line(start: p(start), end: p(end), color: color)
        case .rect(let origin, let size, let color):
            return .polygon(points: [origin, Vector3(x: origin.x + size.x, y: origin.y, z: origin.z), origin + size, Vector3(x: origin.x, y: origin.y + size.y, z: origin.z)].map(p), color: color)
        case .fillRect(let origin, let size, let color):
            return .fillPolygon(points: [origin, Vector3(x: origin.x + size.x, y: origin.y, z: origin.z), origin + size, Vector3(x: origin.x, y: origin.y + size.y, z: origin.z)].map(p), color: color)
        case .polygon(let points, let color):
            return .polygon(points: points.map(p), color: color)
        case .fillPolygon(let points, let color):
            return .fillPolygon(points: points.map(p), color: color)
        case .fillComplexPolygon(let outer, let holes, let color):
            return .fillComplexPolygon(outer: outer.map(p), holes: holes.map { $0.map(p) }, color: color)
        case .gradient(let outer, let holes, let gradientName, let angle, let color1, let color2):
            return .gradient(outer: outer.map(p), holes: holes.map { $0.map(p) }, gradientName: gradientName, angle: angle + transform.rotation, color1: color1, color2: color2)
        case .polyline(let path, let color):
            return .polyline(path: transformPolyline(path, by: transform), color: color)
        case .circle(let center, let radius, let color):
            return .circle(center: p(center), radius: scalar(radius), color: color)
        case .arc(let center, let radius, let startAngle, let endAngle, let color):
            return .arc(center: p(center), radius: scalar(radius), startAngle: startAngle + transform.rotation, endAngle: endAngle + transform.rotation, color: color)
        case .spline(let controlPoints, let knots, let degree, let weights, let color):
            return .spline(controlPoints: controlPoints.map(p), knots: knots, degree: degree, weights: weights, color: color)
        case .penStroke(let vertices, let baseLineWeight, let color):
            return .penStroke(vertices: vertices.map { PenStrokeVertex(position: p($0.position), pressure: $0.pressure, xtilt: $0.xtilt, ytilt: $0.ytilt, rotation: $0.rotation) }, baseLineWeight: scalar(baseLineWeight), color: color)
        case .text(let position, let text, let height, let rotation, let style, let alignH, let alignV, let mtextWidth, let color):
            return .text(position: p(position), text: text, height: scalar(height), rotation: rotation + transform.rotation, style: style, alignH: alignH, alignV: alignV, mtextWidth: mtextWidth.map(scalar), color: color)
        case .ellipse(let center, let majorAxis, let minorRatio, let color):
            return .ellipse(center: p(center), majorAxis: v(majorAxis), minorRatio: minorRatio, color: color)
        case .hatch(let boundary, let pattern, let scale, let angle, let color, let backgroundColor):
            return .hatch(boundary: boundary.map(p), pattern: pattern, scale: scalar(scale), angle: angle + transform.rotation, color: color, backgroundColor: backgroundColor)
        case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, let color, let backgroundColor):
            return .hatchPath(boundary: transformPolyline(boundary, by: transform), holes: holes.map { transformPolyline($0, by: transform) }, pattern: pattern, scale: scalar(scale), angle: angle + transform.rotation, color: color, backgroundColor: backgroundColor)
        case .ray(let start, let direction, let color):
            return .ray(start: p(start), direction: v(direction), color: color)
        case .xline(let point, let direction, let color):
            return .xline(point: p(point), direction: v(direction), color: color)
        case .image(let insertion, let uAxis, let vAxis, let imageName, let clipBoundary, let tint):
            return .image(insertion: p(insertion), uAxis: v(uAxis), vAxis: v(vAxis), imageName: imageName, clipBoundary: clipBoundary?.map(p), tint: tint)
        case .table(let data, let origin, let color):
            return .table(data: data, origin: p(origin), color: color)
        }
    }

    private static func transformPolyline(_ path: CADPolyline, by transform: Transform3D) -> CADPolyline {
        path.transformed(by: transform)
    }
}
