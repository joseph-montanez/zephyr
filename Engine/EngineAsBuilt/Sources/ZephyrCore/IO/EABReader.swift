import Foundation

// =========================================================================
// MARK: - EABReader
//
// Reads Zephyr Binary (EAB) files and produces the full document
// state: layers, blocks, entities, constraints, solved transforms, and
// unit information. Uses the EABFileFormat structures for deserialization.

// =========================================================================
// MARK: - EABReader
// =========================================================================

/// Parses Zephyr Binary (.eab) files into CAD document components.
///
/// Supports full document load and partial (viewport-culled) load via the BVH index.
///
/// Usage:
/// ```swift
/// // Full load
/// let (layers, blocks, entities, constraints, solved, unit) = try EABReader.readDocument(from: url)
///
/// // Header-only (quick inspection)
/// let header = try EABReader.readHeader(from: url)
///
/// // Partial load (viewport-culled)
/// let doc = try EABReader.readPartial(from: url, viewport: someBoundingBox)
/// ```
public enum EABReader {

    // MARK: - Error

    public enum EABError: Error {
        case invalidMagic
        case unsupportedVersion(UInt32)
        case corruptedSectionTable
        case sectionNotFound(EABSectionType)
        case readError(String)
    }

    // MARK: - Helpers

    /// Safely convert a UInt64 to Int, returning nil if it exceeds Int.max.
    private static func safeInt(_ value: UInt64) -> Int? {
        guard value <= UInt64(Int.max) else { return nil }
        return Int(value)
    }

    /// Create a Range<Int> that is guaranteed to be within [0, count].
    /// Returns nil if offset is negative, size is non-positive, or the range overflows/overruns.
    private static func checkedRange(offset: Int, size: Int, count: Int) -> Range<Int>? {
        guard offset >= 0, size > 0, offset <= count else { return nil }
        let (end, overflow) = offset.addingReportingOverflow(size)
        guard !overflow, end <= count else { return nil }
        return offset..<end
    }

    // MARK: - Public API: Full Document Load

    /// Read a complete .eab file and return all views.
    /// Returns an array of `DrawingView` ready for `TabManager`.
    public static func readViews(from url: URL) throws -> [DrawingView] {
        let data = try Data(contentsOf: url)  // no .mappedIfSafe — file may be replaced atomically
        let views = try readViews(from: data)
        let fileName = url.lastPathComponent
        for view in views {
            view.document.finalizeOpen(sourceFileName: fileName, layoutName: view.name)
        }
        return views
    }

    /// Read views from in-memory Data.
    public static func readViews(from data: Data) throws -> [DrawingView] {
        let r = BinaryReader(data: data)
        let magic = r.readUInt32()
        
        if magic == EABArchiveMagic {
            // It's a V7 multi-view archive.
            // Try to parse its directory; if that yields garbage offsets (e.g. from the old
            // 16-byte header reservation bug), fall back to scanning for embedded V6 documents.
            if let views = try? parseV7Archive(data: data, r: r) {
                return views
            }
            // V7 directory corrupted — scan for V6 payloads inside the raw data.
            print("[EABReader] V7 directory appears corrupted; recovering by scanning for V6 data.")
            if let recovered = try? recoverV6Documents(data: data) {
                return recovered
            }
            throw EABError.readError("Unable to parse V7 archive — directory corrupted and no V6 payloads found.")
        } else {
            // Fallback: Legacy single-document EAB
            let components = try readDocument(from: data)
            let doc = CADDocument()
            doc.importEAB(
                layers: components.layers,
                blocks: components.blocks,
                entities: components.entities,
                constraints: components.constraints,
                solvedTransforms: components.solvedTransforms,
                unit: components.unit,
                textStyles: components.textStyles,
                dimensionStyles: components.dimensionStyles,
                leaderStyles: components.leaderStyles,
                currentLeaderStyleName: components.currentLeaderStyleName,
                mlineStyles: components.mlineStyles,
                currentMlineStyleName: components.currentMlineStyleName,
                linetypePatterns: components.linetypePatterns,
                globalLineTypeScale: components.globalLineTypeScale,
                autoContrastTrueColor: components.autoContrastTrueColor,
                activeLayerID: components.activeLayerID,
                imageStore: components.imageStore,
                xrefHostFolder: components.xrefHostFolder,
                unloadedXrefs: components.unloadedXrefs,
                imageDefinitions: components.imageDefinitions,
                pdfDefinitions: components.pdfDefinitions,
                groups: components.groups,
                insertionBase: components.insertionBase
            )
            doc.paperSpaceLinetypeScale = components.paperSpaceLinetypeScale
            doc.layoutSettings = components.layoutSettings
            doc.plotSettings = components.plotSettings
            doc.viewportLayerOverrides = components.viewportOverrides
            if let storedDefs = readViewportDefinitions(from: data) {
                doc.storedViewportDefinitions = storedDefs
            }
            if let layerStates = readLayerStates(from: data) {
                doc.layerStates = layerStates.states
                doc.layerFilters = layerStates.filters
            }
            return [DrawingView(name: "Model", kind: .model, document: doc)]
        }
    }

    /// Read a complete .eab file and return all components.
    /// Returns components ready for `CADDocument.importEAB(...)`.
    public static func readDocument(from url: URL) throws -> (
        layers: [Layer],
        blocks: [CADBlock],
        entities: [CADEntity],
        constraints: [CADConstraint],
        solvedTransforms: [UUID: Transform3D],
        unit: CADUnit,
        textStyles: [String: CADTextStyle],
        dimensionStyles: [String: CADDimensionStyle],
        leaderStyles: [String: CADLeaderStyle],
        currentLeaderStyleName: String,
        mlineStyles: [String: CADMlineStyle],
        currentMlineStyleName: String,
        linetypePatterns: [String: [Double]],
        activeLayerID: UUID?,
        imageStore: [String: CADImageAsset],
        xrefHostFolder: String?,
        unloadedXrefs: Set<UUID>,
        imageDefinitions: [CADImageDefinition],
        pdfDefinitions: [CADPdfDefinition],
        groups: [CADGroup],
        globalLineTypeScale: Double,
        autoContrastTrueColor: Bool,
        insertionBase: Vector3,
        paperSpaceLinetypeScale: Int,
        layoutSettings: CADLayoutSettings?,
        plotSettings: CADPlotSettings?,
        viewportOverrides: ViewportOverrideMap
    ) {
        let data = try Data(contentsOf: url)
        return try readDocument(from: data)
    }

    // MARK: - V7 Recovery Helpers

    private struct ParsedViewEntry {
        let name: String
        let kind: DXFDrawingViewKind
        let cameraState: CameraState
        let dataOffset: Int
        let dataSize: Int
    }

    /// Parse a V7 archive directory. Validates ALL entries before reading any payload.
    /// Returns nil if any directory entry has out-of-bounds or overflowed offsets.
    private static func parseV7Archive(data: Data, r: BinaryReader) throws -> [DrawingView]? {
        let version = r.readUInt32()
        guard version <= EABVersion else { throw EABError.unsupportedVersion(version) }

        let viewCount = Int(r.readUInt32())
        guard viewCount > 0, viewCount < 10_000 else { return nil }

        let rawDirOffset = r.readUInt64()
        guard let directoryOffset = safeInt(rawDirOffset),
              directoryOffset >= 16, directoryOffset < data.count else { return nil }

        let dirReader = BinaryReader(
            data: data, startOffset: directoryOffset,
            usesLongStringSentinel: version >= EABVersionLongStrings)

        // Phase 1: collect and validate every entry
        var entries: [ParsedViewEntry] = []
        for _ in 0..<viewCount {
            // Need at least: name (2+len), kind (1), camera (32), offset (8), size (8)
            guard dirReader.canRead(1 + 32 + 8 + 8) else { return nil }

            let name = dirReader.readString()
            let kindRaw = dirReader.readUInt8()
            let kind: DXFDrawingViewKind = (kindRaw == 0) ? .model : .sheet

            let camX = dirReader.readFloat64()
            let camY = dirReader.readFloat64()
            let camZoom = dirReader.readFloat64()
            let camRot = dirReader.readFloat64()

            let rawViewOffset = dirReader.readUInt64()
            let rawViewSize = dirReader.readUInt64()

            guard let dataOffset = safeInt(rawViewOffset),
                  let dataSize = safeInt(rawViewSize) else { return nil }

            // Offset must be after the directory and within the file
            guard dataOffset > directoryOffset,
                  checkedRange(offset: dataOffset, size: dataSize, count: data.count) != nil
            else { return nil }

            entries.append(ParsedViewEntry(
                name: name, kind: kind,
                cameraState: CameraState(offsetX: camX, offsetY: camY, zoom: camZoom, rotation: camRot),
                dataOffset: dataOffset, dataSize: dataSize
            ))
        }

        // Phase 2: read each validated view payload
        var views: [DrawingView] = []
        for entry in entries {
            guard let range = checkedRange(offset: entry.dataOffset, size: entry.dataSize, count: data.count)
            else { return nil }

            let viewData = data.subdata(in: range)
            let components = try readDocument(from: viewData)

            let doc = CADDocument()
            doc.importEAB(
                layers: components.layers,
                blocks: components.blocks,
                entities: components.entities,
                constraints: components.constraints,
                solvedTransforms: components.solvedTransforms,
                unit: components.unit,
                textStyles: components.textStyles,
                dimensionStyles: components.dimensionStyles,
                leaderStyles: components.leaderStyles,
                currentLeaderStyleName: components.currentLeaderStyleName,
                mlineStyles: components.mlineStyles,
                currentMlineStyleName: components.currentMlineStyleName,
                linetypePatterns: components.linetypePatterns,
                globalLineTypeScale: components.globalLineTypeScale,
                autoContrastTrueColor: components.autoContrastTrueColor,
                activeLayerID: components.activeLayerID,
                imageStore: components.imageStore,
                xrefHostFolder: components.xrefHostFolder,
                unloadedXrefs: components.unloadedXrefs,
                imageDefinitions: components.imageDefinitions,
                pdfDefinitions: components.pdfDefinitions,
                groups: components.groups,
                insertionBase: components.insertionBase
            )
            doc.paperSpaceLinetypeScale = components.paperSpaceLinetypeScale
            doc.layoutSettings = components.layoutSettings
            doc.plotSettings = components.plotSettings
            doc.viewportLayerOverrides = components.viewportOverrides
            if let storedDefs = readViewportDefinitions(from: viewData) {
                doc.storedViewportDefinitions = storedDefs
            }
            if let layerStates = readLayerStates(from: viewData) {
                doc.layerStates = layerStates.states
                doc.layerFilters = layerStates.filters
            }

            views.append(DrawingView(name: entry.name, kind: entry.kind,
                                     document: doc, cameraState: entry.cameraState))
        }

        return views
    }

    /// Scan raw data for V6 documents (magic = EABMagic) and recover them as DrawingViews.
    private static func recoverV6Documents(data: Data) throws -> [DrawingView]? {
        let magicBytes = LittleEndianBytes.data(EABMagic.littleEndian)
        var views: [DrawingView] = []
        var searchStart = 20  // Skip V7 header region

        while searchStart < data.count - 4 {
            guard let range = data.range(of: magicBytes, in: searchStart..<data.count) else { break }
            let offset = range.lowerBound
            let size = data.count - offset
            guard let viewRange = checkedRange(offset: offset, size: size, count: data.count) else { break }
            let viewData = data.subdata(in: viewRange)
            do {
                let components = try readDocument(from: viewData)
                let doc = CADDocument()
                doc.importEAB(
                    layers: components.layers,
                    blocks: components.blocks,
                    entities: components.entities,
                    constraints: components.constraints,
                    solvedTransforms: components.solvedTransforms,
                    unit: components.unit,
                    textStyles: components.textStyles,
                    dimensionStyles: components.dimensionStyles,
                    linetypePatterns: components.linetypePatterns,
                    globalLineTypeScale: components.globalLineTypeScale,
                    autoContrastTrueColor: components.autoContrastTrueColor,
                    activeLayerID: components.activeLayerID,
                    imageStore: components.imageStore,
                    xrefHostFolder: components.xrefHostFolder,
                    unloadedXrefs: components.unloadedXrefs,
                    imageDefinitions: components.imageDefinitions,
                    pdfDefinitions: components.pdfDefinitions,
                    groups: components.groups,
                    insertionBase: components.insertionBase
                )
                doc.paperSpaceLinetypeScale = components.paperSpaceLinetypeScale
                doc.layoutSettings = components.layoutSettings
                doc.plotSettings = components.plotSettings
                doc.viewportLayerOverrides = components.viewportOverrides
                if let layerStates = readLayerStates(from: viewData) {
                    doc.layerStates = layerStates.states
                    doc.layerFilters = layerStates.filters
                }
                views.append(DrawingView(name: "Recovered", kind: .model, document: doc,
                                         cameraState: CameraState(offsetX: 0, offsetY: 0, zoom: 1, rotation: 0)))
            } catch {
                // This magic might be a false positive inside image data etc. Continue scanning.
            }
            searchStart = offset + 4
        }

        return views.isEmpty ? nil : views
    }

    /// Read from in-memory Data.
    public static func readDocument(from data: Data) throws -> (
        layers: [Layer],
        blocks: [CADBlock],
        entities: [CADEntity],
        constraints: [CADConstraint],
        solvedTransforms: [UUID: Transform3D],
        unit: CADUnit,
        textStyles: [String: CADTextStyle],
        dimensionStyles: [String: CADDimensionStyle],
        leaderStyles: [String: CADLeaderStyle],
        currentLeaderStyleName: String,
        mlineStyles: [String: CADMlineStyle],
        currentMlineStyleName: String,
        linetypePatterns: [String: [Double]],
        activeLayerID: UUID?,
        imageStore: [String: CADImageAsset],
        xrefHostFolder: String?,
        unloadedXrefs: Set<UUID>,
        imageDefinitions: [CADImageDefinition],
        pdfDefinitions: [CADPdfDefinition],
        groups: [CADGroup],
        globalLineTypeScale: Double,
        autoContrastTrueColor: Bool,
        insertionBase: Vector3,
        paperSpaceLinetypeScale: Int,
        layoutSettings: CADLayoutSettings?,
        plotSettings: CADPlotSettings?,
        viewportOverrides: ViewportOverrideMap
    ) {
        let header = try parseHeader(from: data)
        let rawTableOffset = header.sectionTableOffset; guard rawTableOffset <= UInt64(Int.max) else { throw EABError.readError("Section table offset exceeds Int.max") }; let entries = try parseSectionTable(from: data, at: Int(rawTableOffset))

        var layers: [Layer] = []
        var blocks: [CADBlock] = []
        var entities: [CADEntity] = []
        var constraints: [CADConstraint] = []
        var solvedTransforms: [UUID: Transform3D] = [:]
        var textStyles: [String: CADTextStyle] = ["Standard": .standard]
        var dimensionStyles: [String: CADDimensionStyle] = [:]
        var leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard]
        var currentLeaderStyleName = "Standard"
        var mlineStyles: [String: CADMlineStyle] = ["Standard": .standard]
        var currentMlineStyleName = "Standard"
        var linetypePatterns: [String: [Double]] = [:]
        var activeLayerID: UUID? = nil
        var autoContrastTrueColor = true
        var globalLineTypeScale = 1.0
        var paperSpaceLinetypeScale = 1
        var insertionBase: Vector3 = .zero
        var layoutSettings: CADLayoutSettings? = nil
        var plotSettings: CADPlotSettings? = nil
        var loadedImageStore: [String: CADImageAsset] = [:]
        var xrefHostFolder: String? = nil
        var unloadedXrefs: Set<UUID> = []
        var xrefDescriptors: [UUID: CADXrefDescriptor] = [:]
        var imageDefinitions: [CADImageDefinition] = []
        var pdfDefinitions: [CADPdfDefinition] = []
        var groups: [CADGroup] = []
        var viewportOverrides: ViewportOverrideMap = [:]

        for entry in entries {
            let reader = BinaryReader(
                data: data, startOffset: safeInt(entry.offset) ?? 0,
                usesLongStringSentinel: header.version >= EABVersionLongStrings)
            switch entry.type {
            case .layers:
                layers = try parseLayers(reader, version: header.version)
            case .blocks:
                blocks = try parseBlocks(reader, version: header.version)
            case .entities:
                entities = try parseEntities(reader, version: header.version)
            case .constraints:
                constraints = try parseConstraints(reader)
            case .solved:
                solvedTransforms = try parseSolvedTransforms(reader)
            case .textStyles:
                textStyles = try parseTextStyles(reader, version: header.version)
            case .dimensionStyles:
                dimensionStyles = try parseDimensionStyles(reader)
            case .leaderStyles:
                let parsed = try parseLeaderStyles(reader)
                leaderStyles = parsed.styles
                currentLeaderStyleName = parsed.currentName
            case .mlineStyles:
                let parsed = try parseMlineStyles(reader)
                mlineStyles = parsed.styles
                currentMlineStyleName = parsed.currentName
            case .lineTypes:
                linetypePatterns = try parseLinetypePatterns(reader)
            case .images:
                loadedImageStore = try parseImageStore(reader)
            case .metadata:
                let meta = try parseMetadataPayload(reader)
                activeLayerID = meta.activeLayerID
                autoContrastTrueColor = meta.autoContrastTrueColor
                globalLineTypeScale = meta.globalLineTypeScale
                insertionBase = meta.insertionBase
                paperSpaceLinetypeScale = meta.paperSpaceLinetypeScale
            case .xrefs:
                let parsed = parseXrefs(reader)
                xrefHostFolder = parsed.hostFolder
                unloadedXrefs = parsed.unloaded
                xrefDescriptors = parsed.descriptors
            case .mediaDefinitions:
                let parsed = parseMediaDefinitions(reader)
                imageDefinitions = parsed.image
                pdfDefinitions = parsed.pdf
            case .groups:
                groups = parseGroups(reader)
            case .layoutSettings:
                let parsedLayout = parseLayoutSettings(reader)
                layoutSettings = parsedLayout.layout
                plotSettings = parsedLayout.plot
            case .viewportOverrides:
                viewportOverrides = parseViewportOverrides(reader)
            default:
                break  // skip unknown sections
            }
        }

        blocks = blocks.map { block in
            guard let descriptor = xrefDescriptors[block.handle] else { return block }
            var copy = block
            copy.xrefDescriptor = descriptor
            return copy
        }
        return (layers, blocks, entities, constraints, solvedTransforms, header.unit,
                textStyles, dimensionStyles, leaderStyles, currentLeaderStyleName,
                mlineStyles, currentMlineStyleName,
                linetypePatterns, activeLayerID, loadedImageStore,
                xrefHostFolder, unloadedXrefs, imageDefinitions, pdfDefinitions, groups,
                globalLineTypeScale, autoContrastTrueColor, insertionBase,
                paperSpaceLinetypeScale, layoutSettings, plotSettings,
                viewportOverrides)
    }

    private static func parseXrefs(
        _ r: BinaryReader
    ) -> (hostFolder: String?, descriptors: [UUID: CADXrefDescriptor], unloaded: Set<UUID>) {
        let folder = r.readString()
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "xrefs")
        var descriptors: [UUID: CADXrefDescriptor] = [:]
        var unloaded: Set<UUID> = []
        for _ in 0..<count {
            let handle = r.readUUID()
            let savedPath = r.readString()
            let isOverlay = r.readUInt8() != 0
            let isUnloaded = r.readUInt8() != 0
            descriptors[handle] = CADXrefDescriptor(savedPath: savedPath, isOverlay: isOverlay)
            if isUnloaded { unloaded.insert(handle) }
        }
        return (folder.isEmpty ? nil : folder, descriptors, unloaded)
    }

    private static func parseMlineStyles(
        _ r: BinaryReader
    ) throws -> (styles: [String: CADMlineStyle], currentName: String) {
        let currentName = r.readString()
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "mlineStyles")
        var styles: [String: CADMlineStyle] = [:]
        let decoder = JSONDecoder()
        for _ in 0..<count {
            let styleName = r.readString()
            let jsonString = r.readString()
            if let data = jsonString.data(using: .utf8),
               var style = try? decoder.decode(CADMlineStyle.self, from: data) {
                style.name = styleName
                styles[styleName] = style
            } else {
                styles[styleName] = CADMlineStyle(name: styleName)
            }
        }
        if styles.isEmpty { styles["Standard"] = .standard }
        return (styles, currentName.isEmpty ? "Standard" : currentName)
    }

    private static func parseGroups(
        _ r: BinaryReader
    ) -> [CADGroup] {
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "groups")
        var groups: [CADGroup] = []
        for _ in 0..<count {
            let name = r.readString()
            let memberCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "groups.members")
            var members: [UUID] = []
            for _ in 0..<memberCount {
                members.append(r.readUUID())
            }
            let isSelectable = r.readUInt8() != 0
            groups.append(CADGroup(name: name, members: members, isSelectable: isSelectable))
        }
        return groups
    }

    public static func readViewportDefinitions(from data: Data) -> [DXFImporter.SheetViewport]? {
        guard let header = try? parseHeader(from: data),
              let tableOffset = safeInt(header.sectionTableOffset),
              let entries = try? parseSectionTable(from: data, at: tableOffset),
              let section = entries.first(where: { $0.type == .viewportDefinitions }),
              let start = safeInt(section.offset) else { return nil }
        let reader = BinaryReader(
            data: data, startOffset: start,
            usesLongStringSentinel: header.version >= EABVersionLongStrings)
        return parseViewportDefinitions(reader)
    }

    static func parseViewportDefinitions(_ r: BinaryReader) -> [DXFImporter.SheetViewport] {
        guard r.remaining >= 4 else { return [] }
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "viewportDefinitions")
        var defs: [DXFImporter.SheetViewport] = []
        defs.reserveCapacity(count)
        for _ in 0..<count {
            // 10 doubles + 2 ints + 2 strings (2B prefix each) + 1 byte.
            guard r.remaining >= 93 else { return [] }
            let paperCenterX = r.readFloat64()
            let paperCenterY = r.readFloat64()
            let paperWidth = r.readFloat64()
            let paperHeight = r.readFloat64()
            let status = Int(r.readInt32())
            let id = Int(r.readInt32())
            let viewCenterX = r.readFloat64()
            let viewCenterY = r.readFloat64()
            let viewTargetX = r.readFloat64()
            let viewTargetY = r.readFloat64()
            let viewHeight = r.readFloat64()
            let twistAngle = r.readFloat64()
            let layerName = r.readString()
            let stableID = r.readString()
            let flags = r.readUInt8()
            let isLocked = (flags & 1) != 0
            let hasNonRectangularClip = (flags & 2) != 0
            defs.append(DXFImporter.SheetViewport(
                paperCenterX: paperCenterX, paperCenterY: paperCenterY,
                paperWidth: paperWidth, paperHeight: paperHeight,
                status: status, id: id,
                viewCenterX: viewCenterX, viewCenterY: viewCenterY,
                viewTargetX: viewTargetX, viewTargetY: viewTargetY,
                viewHeight: viewHeight, twistAngle: twistAngle,
                layerName: layerName, stableID: stableID, isLocked: isLocked,
                hasNonRectangularClip: hasNonRectangularClip))
        }
        return defs
    }

    static func parseViewportOverrides(_ r: BinaryReader) -> ViewportOverrideMap {
        var map: ViewportOverrideMap = [:]
        let viewportCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "viewportOverrides")
        for _ in 0..<viewportCount {
            let viewportKey = r.readString()
            let entryCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "viewportOverrides.entries")
            var deltas: [String: ViewportLayerOverride] = [:]
            for _ in 0..<entryCount {
                let layerKey = r.readString()
                var override = ViewportLayerOverride()
                override.frozen = r.readUInt8() != 0
                if r.readUInt8() != 0 {
                    let colorVal = r.readUInt32()
                    override.color = ColorRGBA(
                        r: UInt8((colorVal >> 24) & 0xFF),
                        g: UInt8((colorVal >> 16) & 0xFF),
                        b: UInt8((colorVal >> 8) & 0xFF),
                        a: UInt8(colorVal & 0xFF))
                }
                let colorKind = r.readUInt8()
                let aciValue = Int(r.readInt32())
                let bookName = r.readString()
                switch colorKind {
                case 0 where (1...255).contains(aciValue):
                    override.colorSource = .aci(aciValue)
                case 1:
                    override.colorSource = .trueColor
                case 2 where !bookName.isEmpty:
                    override.colorSource = .colorBook(name: bookName)
                default:
                    override.colorSource = nil
                }
                if r.readUInt8() != 0 { override.lineType = r.readString() }
                if r.readUInt8() != 0 { override.lineWeight = r.readFloat64() }
                if r.readUInt8() != 0 {
                    override.transparency = Layer.clampedTransparency(Int(r.readUInt8()))
                }
                if r.readUInt8() != 0 { override.plotStyleName = r.readString() }
                if !override.isEmpty { deltas[layerKey] = override }
            }
            if !viewportKey.isEmpty, !deltas.isEmpty { map[viewportKey] = deltas }
        }
        return map
    }

    /// Parse the additive Phase 4 layerStates section (named states +
    /// filters). Unknown filter-kind tags fall back to `.all` so newer
    /// writers stay readable.
    static func parseLayerStates(_ r: BinaryReader) -> (
        states: [String: LayerState], filters: [String: LayerFilter]
    ) {
        var states: [String: LayerState] = [:]
        var filters: [String: LayerFilter] = [:]
        let stateCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "layerStates")
        for _ in 0..<stateCount {
            let name = r.readString()
            let stateDescription = r.readString()
            let mask = LayerStatePropertyMask(rawValue: r.readUInt32())
            let turnOff = r.readUInt8() != 0
            let entryCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "layerStates.entries")
            var entries: [String: LayerStateEntry] = [:]
            for _ in 0..<entryCount {
                let layerName = r.readString()
                let isVisible = r.readUInt8() != 0
                let bits = r.readUInt8()
                let plottable = r.readUInt8() != 0
                let colorKind = r.readUInt8()
                let aci = Int(r.readInt32())
                let bookName = r.readString()
                let colorVal = r.readUInt32()
                let color = ColorRGBA(
                    r: UInt8((colorVal >> 24) & 0xFF),
                    g: UInt8((colorVal >> 16) & 0xFF),
                    b: UInt8((colorVal >> 8) & 0xFF),
                    a: UInt8(colorVal & 0xFF))
                let source: LayerColorSource
                switch colorKind {
                case 2 where !bookName.isEmpty:
                    source = .colorBook(name: bookName)
                case 1:
                    source = .trueColor
                default:
                    source = .aci(max(1, min(255, aci)))
                }
                let entry = LayerStateEntry(
                    layerName: layerName,
                    isVisible: isVisible,
                    isFrozen: (bits & 1) != 0,
                    freezeInNewViewports: (bits & 2) != 0,
                    isLocked: (bits & 4) != 0,
                    isPlottable: plottable,
                    color: color,
                    colorSource: source,
                    lineType: r.readString(),
                    lineWeight: r.readFloat64(),
                    transparency: Int(r.readUInt8()),
                    plotStyleName: r.readString(),
                    layerDescription: r.readString())
                entries[entry.key] = entry
            }
            let state = LayerState(
                name: name, stateDescription: stateDescription,
                mask: mask, turnOffLayersNotInState: turnOff, entries: entries)
            states[state.key] = state
        }
        let filterCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "layerStates.filters")
        for _ in 0..<filterCount {
            let name = r.readString()
            let kindTag = r.readUInt8()
            var kind = LayerFilter.Kind.all
            if kindTag == 1 {
                kind = .property(LayerPropertyFilter.readFields(from: r))
            } else if kindTag == 2 {
                let memberCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "layerStates.filterMembers")
                var members = Set<String>()
                for _ in 0..<memberCount { members.insert(r.readString()) }
                kind = .group(members: members)
            }
            let inverted = r.readUInt8() != 0
            let filter = LayerFilter(name: name, kind: kind, inverted: inverted)
            filters[filter.key] = filter
        }
        return (states, filters)
    }

    /// Read the additive Phase 4 layerStates section, when present.
    /// Returns nil for files written before the section existed.
    public static func readLayerStates(from data: Data) -> (
        states: [String: LayerState], filters: [String: LayerFilter]
    )? {
        guard let header = try? parseHeader(from: data),
              let tableOffset = safeInt(header.sectionTableOffset),
              let entries = try? parseSectionTable(from: data, at: tableOffset),
              let section = entries.first(where: { $0.type == .layerStates }),
              let start = safeInt(section.offset) else { return nil }
        let reader = BinaryReader(
            data: data, startOffset: start,
            usesLongStringSentinel: header.version >= EABVersionLongStrings)
        return parseLayerStates(reader)
    }

    private static func parseLayoutSettings(
        _ r: BinaryReader
    ) -> (layout: CADLayoutSettings?, plot: CADPlotSettings?) {
        guard r.remaining >= 2 else { return (nil, nil) }
        let paperName = r.readString()
        guard r.remaining >= 6 * 8 + 4 + 4 else { return (nil, nil) }
        let width = r.readFloat64()
        let height = r.readFloat64()
        let marginLM = r.readFloat64()
        let marginBM = r.readFloat64()
        let marginRM = r.readFloat64()
        let marginTM = r.readFloat64()
        let units = Int(r.readInt32())
        let rotation = Int(r.readInt32())
        func paperOnly() -> (layout: CADLayoutSettings?, plot: CADPlotSettings?) {
            let layout = CADLayoutSettings(
                paperName: paperName.isEmpty ? nil : paperName,
                paperWidthMM: width, paperHeightMM: height,
                marginLM: marginLM, marginBM: marginBM,
                marginRM: marginRM, marginTM: marginTM,
                plotPaperUnits: units, plotRotation: rotation)
            return (layout, CADPlotSettings(
                paperName: layout.paperName,
                paperWidthMM: layout.paperWidthMM,
                paperHeightMM: layout.paperHeightMM,
                marginLM: layout.marginLM, marginBM: layout.marginBM,
                marginRM: layout.marginRM, marginTM: layout.marginTM,
                plotPaperUnits: layout.plotPaperUnits,
                plotRotation: layout.plotRotation))
        }
        func readStr() -> String? {
            guard r.remaining >= 2 else { return nil }
            return r.readString()
        }
        func readDbl() -> Double? {
            guard r.remaining >= 8 else { return nil }
            return r.readFloat64()
        }
        func readI32() -> Int? {
            guard r.remaining >= 4 else { return nil }
            return Int(r.readInt32())
        }
        guard let pageSetup = readStr(),
              let config = readStr(),
              let media = readStr(),
              let view = readStr(),
              let style = readStr(),
              let oX = readDbl(), let oY = readDbl(),
              let wMinX = readDbl(), let wMinY = readDbl(),
              let wMaxX = readDbl(), let wMaxY = readDbl(),
              let num = readDbl(), let den = readDbl(),
              let factor = readDbl(),
              let imgX = readDbl(), let imgY = readDbl(),
              let flags = readI32(),
              let type = readI32(),
              let stdType = readI32(),
              let shade = readI32(),
              let shadeRes = readI32(),
              let shadeDPI = readI32(),
              let layoutFlags = readI32() else {
            return paperOnly()
        }
        let layout = CADLayoutSettings(
            paperName: paperName.isEmpty ? nil : paperName,
            paperWidthMM: width, paperHeightMM: height,
            marginLM: marginLM, marginBM: marginBM,
            marginRM: marginRM, marginTM: marginTM,
            plotPaperUnits: units, plotRotation: rotation)
        // Phase 0b trailing extras (transparency + PDF options). Pre-0b
        // payloads end at layoutFlags; missing bytes yield defaults.
        var plotTransparency = false
        var pdfOptions = PDFOptions()
        if r.remaining >= 1 + 4 + 4 + 4 + 4 {
            plotTransparency = r.readUInt8() != 0
            let vDPI = Int(r.readInt32()), rDPI = Int(r.readInt32())
            let merge = Int(r.readInt32())
            let li = r.readUInt8() != 0, hl = r.readUInt8() != 0
            let cf = r.readUInt8() != 0, cg = r.readUInt8() != 0
            pdfOptions = PDFOptions(
                vectorDPI: vDPI, rasterDPI: rDPI,
                mergeControl: merge == 1 ? .mergeLines : .overwriteLines,
                includeLayerInfo: li, includeHyperlinks: hl,
                captureFonts: cf, convertTextToGeometry: cg)
        }
        return (layout, CADPlotSettings(
            paperName: layout.paperName,
            paperWidthMM: width, paperHeightMM: height,
            marginLM: marginLM, marginBM: marginBM,
            marginRM: marginRM, marginTM: marginTM,
            plotPaperUnits: units, plotRotation: rotation,
            pageSetupName: pageSetup,
            plotConfigName: config,
            canonicalMediaName: media,
            plotViewName: view,
            styleSheet: style,
            plotOriginXMM: oX, plotOriginYMM: oY,
            plotWindowMinX: wMinX, plotWindowMinY: wMinY,
            plotWindowMaxX: wMaxX, plotWindowMaxY: wMaxY,
            customScaleNumerator: num, customScaleDenominator: den,
            standardScaleFactor: factor,
            paperImageOriginX: imgX, paperImageOriginY: imgY,
            plotFlags: flags,
            plotType: type,
            standardScaleType: stdType,
            shadePlotMode: shade,
            shadePlotResolution: shadeRes,
            shadePlotCustomDPI: shadeDPI,
            layoutFlags: layoutFlags,
            plotTransparency: plotTransparency,
            pdfOptions: pdfOptions))
    }

    /// Named page setups section (plotSetups). Each entry is length-prefixed;
    /// unknown trailing bytes inside an entry are ignored for forward compat.
    private static func parsePlotSetups(_ r: BinaryReader) -> [CADNamedPageSetup] {
        guard r.remaining >= 4 else { return [] }
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "plotSetups")
        var out: [CADNamedPageSetup] = []
        for _ in 0..<count {
            guard r.remaining >= 2 else { break }
            let name = r.readString()
            guard r.remaining >= 1 + 4 else { break }
            let isModel = r.readUInt8() != 0
            let byteCount = safeCount(r.readUInt32(), limit: 1 << 20, label: "plotSetups.entry")
            guard r.remaining >= byteCount else { break }
            let payload = r.readBytes(count: byteCount)
            let pr = BinaryReader(data: payload)
            let parsed = parseLayoutSettings(pr)
            var settings = parsed.plot ?? CADPlotSettings()
            settings.pageSetupName = name
            if name.isEmpty { continue }
            out.append(CADNamedPageSetup(name: name, settings: settings, isModelType: isModel))
        }
        return out
    }

    /// Drawing-scoped named page setups stored in an .eab file (union across
    /// views; first wins on case-insensitive name collision).
    public static func readNamedPageSetups(from data: Data) throws -> [CADNamedPageSetup] {
        let r = BinaryReader(data: data)
        let magic = r.readUInt32()
        if magic == EABArchiveMagic {
            let version = r.readUInt32()
            _ = r.readUInt32() // viewCount (re-walked below)
            let rawDirOffset = r.readUInt64()
            guard let directoryOffset = safeInt(rawDirOffset),
                  directoryOffset >= 16, directoryOffset < data.count else { return [] }
            let dirReader = BinaryReader(
                data: data, startOffset: directoryOffset,
                usesLongStringSentinel: version >= EABVersionLongStrings)
            var ranges: [(offset: Int, size: Int)] = []
            while dirReader.remaining > 0 {
                guard dirReader.canRead(1 + 32 + 8 + 8) else { break }
                _ = dirReader.readString()
                _ = dirReader.readUInt8()
                _ = dirReader.readFloat64(); _ = dirReader.readFloat64()
                _ = dirReader.readFloat64(); _ = dirReader.readFloat64()
                guard let off = safeInt(dirReader.readUInt64()),
                      let size = safeInt(dirReader.readUInt64()),
                      let range = checkedRange(offset: off, size: size, count: data.count) else { break }
                ranges.append((offset: range.lowerBound, size: range.count))
                if ranges.count > 10_000 { break }
            }
            var union: [CADNamedPageSetup] = []
            var seen = Set<String>()
            for range in ranges {
                let viewData = data.subdata(in: range.offset..<(range.offset + range.size))
                for setup in (try? readPlotSetupsSection(from: viewData)) ?? [] {
                    let key = setup.name.uppercased()
                    guard !key.isEmpty, seen.insert(key).inserted else { continue }
                    union.append(setup)
                }
            }
            return union
        }
        return (try? readPlotSetupsSection(from: data)) ?? []
    }

    /// Custom scale list section (scaleList): count + f64 factors.
    private static func parseScaleList(_ r: BinaryReader) -> [Double] {
        guard r.remaining >= 4 else { return [] }
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "scaleList")
        var out: [Double] = []
        for _ in 0..<count {
            guard r.remaining >= 8 else { break }
            let f = r.readFloat64()
            if f.isFinite, f > 0 { out.append(f) }
        }
        return out
    }

    /// Drawing custom scale factors stored in an .eab file (first non-empty
    /// per-view section wins; sections duplicate the drawing-scoped list).
    public static func readScaleList(from data: Data) throws -> [Double] {
        let r = BinaryReader(data: data)
        let magic = r.readUInt32()
        if magic == EABArchiveMagic {
            let version = r.readUInt32()
            _ = r.readUInt32()
            let rawDirOffset = r.readUInt64()
            guard let directoryOffset = safeInt(rawDirOffset),
                  directoryOffset >= 16, directoryOffset < data.count else { return [] }
            let dirReader = BinaryReader(
                data: data, startOffset: directoryOffset,
                usesLongStringSentinel: version >= EABVersionLongStrings)
            while dirReader.remaining > 0 {
                guard dirReader.canRead(1 + 32 + 8 + 8) else { break }
                _ = dirReader.readString()
                _ = dirReader.readUInt8()
                _ = dirReader.readFloat64(); _ = dirReader.readFloat64()
                _ = dirReader.readFloat64(); _ = dirReader.readFloat64()
                guard let off = safeInt(dirReader.readUInt64()),
                      let size = safeInt(dirReader.readUInt64()),
                      let range = checkedRange(offset: off, size: size, count: data.count) else { break }
                let viewData = data.subdata(in: range)
                if let list = try? readScaleListSection(from: viewData), !list.isEmpty {
                    return list
                }
            }
            return []
        }
        return (try? readScaleListSection(from: data)) ?? []
    }

    /// Parse just the scaleList section of one V6 document payload.
    private static func readScaleListSection(from viewData: Data) throws -> [Double] {
        let header = try parseHeader(from: viewData)
        let rawTableOffset = header.sectionTableOffset
        guard rawTableOffset <= UInt64(Int.max) else { return [] }
        let entries = try parseSectionTable(from: viewData, at: Int(rawTableOffset))
        guard let entry = entries.first(where: { $0.type == .scaleList }),
              let off = safeInt(entry.offset), let size = safeInt(entry.size),
              let range = checkedRange(offset: off, size: size, count: viewData.count) else { return [] }
        let sectionData = viewData.subdata(in: range)
        let reader = BinaryReader(
            data: sectionData,
            usesLongStringSentinel: header.version >= EABVersionLongStrings)
        return parseScaleList(reader)
    }

    /// Parse just the plotSetups section of one V6 document payload.
    private static func readPlotSetupsSection(from viewData: Data) throws -> [CADNamedPageSetup] {
        let header = try parseHeader(from: viewData)
        let rawTableOffset = header.sectionTableOffset
        guard rawTableOffset <= UInt64(Int.max) else { return [] }
        let entries = try parseSectionTable(from: viewData, at: Int(rawTableOffset))
        guard let entry = entries.first(where: { $0.type == .plotSetups }),
              let off = safeInt(entry.offset), let size = safeInt(entry.size),
              let range = checkedRange(offset: off, size: size, count: viewData.count) else { return [] }
        let sectionData = viewData.subdata(in: range)
        let reader = BinaryReader(
            data: sectionData,
            usesLongStringSentinel: header.version >= EABVersionLongStrings)
        return parsePlotSetups(reader)
    }

    private static func parseMediaDefinitions(
        _ r: BinaryReader
    ) -> (image: [CADImageDefinition], pdf: [CADPdfDefinition]) {
        var images: [CADImageDefinition] = []
        let imageCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "mediaDefinitions")
        for _ in 0..<imageCount {
            images.append(CADImageDefinition(
                name: r.readString(), savedPath: r.readString(),
                pixelWidth: Int(r.readUInt32()), pixelHeight: Int(r.readUInt32())))
        }
        var pdfs: [CADPdfDefinition] = []
        let pdfCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "mediaDefinitions")
        for _ in 0..<pdfCount {
            pdfs.append(CADPdfDefinition(
                name: r.readString(), savedPath: r.readString(),
                pageNumber: Int(r.readUInt32())))
        }
        return (images, pdfs)
    }

    private static func parseDimensionStyles(_ r: BinaryReader) throws -> [String: CADDimensionStyle] {
        var styles: [String: CADDimensionStyle] = [:]
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "dimensionStyles")
        let decoder = JSONDecoder()
        for _ in 0..<count {
            let styleName = r.readString()
            let jsonString = r.readString()
            if let data = jsonString.data(using: .utf8),
               var style = try? decoder.decode(CADDimensionStyle.self, from: data) {
                // Keys are canonical: archives predate the embedded name,
                // so re-stamp it from the key on every load.
                style.name = styleName
                styles[styleName] = style
            } else {
                styles[styleName] = CADDimensionStyle.default
            }
        }
        if styles.isEmpty { styles["Standard"] = .default }
        return styles
    }

    private static func parseLeaderStyles(_ r: BinaryReader) throws -> (styles: [String: CADLeaderStyle], currentName: String) {
        let currentName = r.readString()
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "leaderStyles")
        let decoder = JSONDecoder()
        var styles: [String: CADLeaderStyle] = [:]
        for _ in 0..<count {
            let name = r.readString()
            let byteCount = safeCount(r.readUInt32(), limit: 16 * 1024 * 1024, label: "leaderStyle")
            let bytes = r.readBytes(count: byteCount)
            if let style = try? decoder.decode(CADLeaderStyle.self, from: bytes) {
                styles[name] = style
            }
        }
        if styles.isEmpty { styles["Standard"] = .standard }
        let resolved = styles.keys.first(where: { $0.caseInsensitiveCompare(currentName) == .orderedSame }) ?? "Standard"
        return (styles, resolved)
    }

    // MARK: - Public API: Header Only

    /// Read just the header for quick inspection (file version, unit, section table).
    public static func readHeader(from url: URL) throws -> EABHeader {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let headerData = try handle.read(upToCount: 32), headerData.count == 32 else {
            throw EABError.readError("File too small for header")
        }
        return try parseHeader(from: headerData)
    }

    // MARK: - Public API: Partial Load (BVH-culled)

    /// Load only the entities and blocks whose bounding boxes intersect the given viewport.
    /// Uses the file's BVH section for spatial filtering.
    public static func readPartial(from url: URL, viewport: BoundingBox3D) throws -> (
        layers: [Layer],
        blocks: [CADBlock],
        entities: [CADEntity],
        constraints: [CADConstraint],
        solvedTransforms: [UUID: Transform3D],
        unit: CADUnit,
        textStyles: [String: CADTextStyle],
        dimensionStyles: [String: CADDimensionStyle],
        leaderStyles: [String: CADLeaderStyle],
        currentLeaderStyleName: String,
        mlineStyles: [String: CADMlineStyle],
        currentMlineStyleName: String,
        linetypePatterns: [String: [Double]],
        activeLayerID: UUID?,
        imageStore: [String: CADImageAsset],
        xrefHostFolder: String?,
        unloadedXrefs: Set<UUID>,
        imageDefinitions: [CADImageDefinition],
        pdfDefinitions: [CADPdfDefinition],
        groups: [CADGroup],
        globalLineTypeScale: Double,
        autoContrastTrueColor: Bool,
        insertionBase: Vector3,
        paperSpaceLinetypeScale: Int,
        layoutSettings: CADLayoutSettings?,
        plotSettings: CADPlotSettings?,
        viewportOverrides: ViewportOverrideMap
    ) {
        let data = try Data(contentsOf: url)
        let header = try parseHeader(from: data)
        let rawTableOffset = header.sectionTableOffset; guard rawTableOffset <= UInt64(Int.max) else { throw EABError.readError("Section table offset exceeds Int.max") }; let entries = try parseSectionTable(from: data, at: Int(rawTableOffset))

        // Find BVH section and query it
        guard let bvhEntry = entries.first(where: { $0.type == .bvh }) else {
            // No BVH — fall back to full load
            return try readDocument(from: data)
        }

        let bvhReader = BinaryReader(data: data, startOffset: safeInt(bvhEntry.offset) ?? 0)
        let tree = try parseBVHTree(bvhReader)
        let (entityIndices, blockIndices) = tree.query(viewport: viewport)

        var layers: [Layer] = []
        var blocks: [CADBlock] = []
        var entities: [CADEntity] = []
        var constraints: [CADConstraint] = []
        var solvedTransforms: [UUID: Transform3D] = [:]
        var textStyles: [String: CADTextStyle] = ["Standard": .standard]
        var dimensionStyles: [String: CADDimensionStyle] = [:]
        var leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard]
        var currentLeaderStyleName = "Standard"
        var mlineStyles: [String: CADMlineStyle] = ["Standard": .standard]
        var currentMlineStyleName = "Standard"
        var linetypePatterns: [String: [Double]] = [:]
        var activeLayerID: UUID? = nil
        var autoContrastTrueColor = true
        var globalLineTypeScale = 1.0
        var paperSpaceLinetypeScale = 1
        var insertionBase: Vector3 = .zero
        var layoutSettings: CADLayoutSettings? = nil
        var plotSettings: CADPlotSettings? = nil
        var loadedImageStore: [String: CADImageAsset] = [:]
        var xrefHostFolder: String? = nil
        var unloadedXrefs: Set<UUID> = []
        var xrefDescriptors: [UUID: CADXrefDescriptor] = [:]
        var imageDefinitions: [CADImageDefinition] = []
        var pdfDefinitions: [CADPdfDefinition] = []
        var groups: [CADGroup] = []
        var viewportOverrides: ViewportOverrideMap = [:]

        for entry in entries {
            let reader = BinaryReader(
                data: data, startOffset: safeInt(entry.offset) ?? 0,
                usesLongStringSentinel: header.version >= EABVersionLongStrings)
            switch entry.type {
            case .layers:
                layers = try parseLayers(reader, version: header.version)
            case .blocks:
                let allBlocks = try parseBlocks(reader, version: header.version)
                blocks = blockIndices.isEmpty ? allBlocks
                    : blockIndices.sorted().compactMap { $0 < allBlocks.count ? allBlocks[$0] : nil }
            case .entities:
                let allEntities = try parseEntities(reader, version: header.version)
                entities = entityIndices.isEmpty ? allEntities
                    : entityIndices.sorted().compactMap { $0 < allEntities.count ? allEntities[$0] : nil }
            case .constraints:
                constraints = try parseConstraints(reader)
            case .solved:
                solvedTransforms = try parseSolvedTransforms(reader)
            case .textStyles:
                textStyles = try parseTextStyles(reader, version: header.version)
            case .dimensionStyles:
                dimensionStyles = try parseDimensionStyles(reader)
            case .leaderStyles:
                let parsed = try parseLeaderStyles(reader)
                leaderStyles = parsed.styles
                currentLeaderStyleName = parsed.currentName
            case .mlineStyles:
                let parsed = try parseMlineStyles(reader)
                mlineStyles = parsed.styles
                currentMlineStyleName = parsed.currentName
            case .lineTypes:
                linetypePatterns = try parseLinetypePatterns(reader)
            case .images:
                loadedImageStore = try parseImageStore(reader)
            case .metadata:
                let meta = try parseMetadataPayload(reader)
                activeLayerID = meta.activeLayerID
                autoContrastTrueColor = meta.autoContrastTrueColor
                globalLineTypeScale = meta.globalLineTypeScale
                insertionBase = meta.insertionBase
                paperSpaceLinetypeScale = meta.paperSpaceLinetypeScale
            case .xrefs:
                let parsed = parseXrefs(reader)
                xrefHostFolder = parsed.hostFolder
                unloadedXrefs = parsed.unloaded
                xrefDescriptors = parsed.descriptors
            case .mediaDefinitions:
                let parsed = parseMediaDefinitions(reader)
                imageDefinitions = parsed.image
                pdfDefinitions = parsed.pdf
            case .groups:
                groups = parseGroups(reader)
            case .layoutSettings:
                let parsedLayout = parseLayoutSettings(reader)
                layoutSettings = parsedLayout.layout
                plotSettings = parsedLayout.plot
            case .viewportOverrides:
                viewportOverrides = parseViewportOverrides(reader)
            default:
                break
            }
        }

        blocks = blocks.map { block in
            guard let descriptor = xrefDescriptors[block.handle] else { return block }
            var copy = block
            copy.xrefDescriptor = descriptor
            return copy
        }
        return (layers, blocks, entities, constraints, solvedTransforms, header.unit,
                textStyles, dimensionStyles, leaderStyles, currentLeaderStyleName,
                mlineStyles, currentMlineStyleName,
                linetypePatterns, activeLayerID, loadedImageStore,
                xrefHostFolder, unloadedXrefs, imageDefinitions, pdfDefinitions, groups,
                globalLineTypeScale, autoContrastTrueColor, insertionBase,
                paperSpaceLinetypeScale, layoutSettings, plotSettings,
                viewportOverrides)
    }

    // MARK: - Header Parsing

    private static func parseHeader(from data: Data) throws -> EABHeader {
        let r = BinaryReader(data: data)
        let magic = r.readUInt32()
        guard magic == EABMagic else { throw EABError.invalidMagic }
        let version = r.readUInt32()
        guard version <= EABVersion else { throw EABError.unsupportedVersion(version) }
        _ = r.readUInt32()  // flags
        let unitRaw = r.readUInt8()
        _ = r.readUInt8()  // reserved[0]
        _ = r.readUInt8()  // reserved[1]
        _ = r.readUInt8()  // reserved[2]
        let tableOffset = r.readUInt64()
        let fileCRC = r.readUInt32()
        // 4 reserved bytes
        _ = r.readUInt32()

        guard let unit = CADUnit(rawValue: unitRaw) else {
            throw EABError.readError("Unknown unit code: \(unitRaw)")
        }
        return EABHeader(unit: unit, sectionTableOffset: tableOffset, fileCRC: fileCRC,
                         version: version)
    }

    // MARK: - Section Table

    private static func parseSectionTable(from data: Data, at offset: Int) throws -> [EABSectionEntry] {
        let r = BinaryReader(data: data, startOffset: offset)
        let count = safeCount(r.readUInt32(), limit: 1000, label: "sectionTable")
        var entries: [EABSectionEntry] = []
        for _ in 0..<count {
            let typeRaw = r.readUInt32()
            let secOffset = r.readUInt64()
            let size = r.readUInt64()
            let compRaw = r.readUInt8()
            _ = r.readUInt8()  // reserved[0]
            _ = r.readUInt8()  // reserved[1]
            _ = r.readUInt8()  // reserved[2]

            guard let type = EABSectionType(rawValue: typeRaw),
                  let comp = EABCompression(rawValue: compRaw) else {
                throw EABError.corruptedSectionTable
            }
            entries.append(EABSectionEntry(type: type, offset: secOffset, size: size, compression: comp))
        }
        return entries
    }

    // MARK: - Safety Limits

    /// Maximum entity count per document to prevent OOM on corrupted files.
    private static let maxSafeEntityCount = 5_000_000
    /// Maximum block count per document.
    private static let maxSafeBlockCount = 500_000
    /// Maximum layer count per document.
    private static let maxSafeLayerCount = 50_000
    /// Maximum primitive count per block/entity.
    private static let maxSafePrimitiveCount = 10_000_000
    /// Maximum vertex count per polyline/polygon.
    private static let maxSafeVertexCount = 1_000_000
    /// Maximum edge count per hatch.
    private static let maxSafeHatchEdgeCount = 100_000
    /// Maximum style count per block.
    private static let maxSafeStyleCount = 100_000
    /// Maximum count for any section array/dict.
    private static let maxSafeSectionCount = 10_000_000

    /// Clamp a UInt32 count to a safe limit, logging a warning if it was exceeded.
    private static func safeCount(_ raw: UInt32, limit: Int, label: String) -> Int {
        let value = Int(raw)
        guard value <= limit else {
            print("[EABReader] WARNING: \(label) count \(value) exceeds limit \(limit), capping")
            return limit
        }
        return value
    }

    // MARK: - Layer Parsing

    static func parseLayers(_ r: BinaryReader, version: UInt32) throws -> [Layer] {
        let count = safeCount(r.readUInt32(), limit: maxSafeLayerCount, label: "layers")
        var layers: [Layer] = []
        for _ in 0..<count {
            let handle = r.readUUID()
            let name = r.readString()
            let flags = r.readUInt8()
            let lineWeight = Double(r.readFloat32())
            let colorVal = r.readUInt32()
            let rComp = UInt8((colorVal >> 24) & 0xFF)
            let gComp = UInt8((colorVal >> 16) & 0xFF)
            let bComp = UInt8((colorVal >> 8) & 0xFF)
            let aComp = UInt8(colorVal & 0xFF)
            let resolvedColor = ColorRGBA(r: rComp, g: gComp, b: bComp, a: aComp)
            let isVisible = (flags & 0x01) != 0
            // Opacity added in EAB version 3
            let opacity: Double = version >= 3 ? r.readFloat64() : 1.0
            let lineType = r.readString()
            let isPlottable: Bool
            let plotStyleHandle: String?
            if version >= 9 {
                let plotFlags = r.readUInt8()
                isPlottable = (plotFlags & 0x01) != 0
                plotStyleHandle = (plotFlags & 0x02) != 0 ? r.readString() : nil
            } else {
                isPlottable = true
                plotStyleHandle = nil
            }
            // Phase-1 parity tail (added in EAB v23). Older files keep
            // legacy defaults: visible-state only, opacity-derived
            // transparency, inferred color intent, reconciled.
            let stateFlags: UInt8
            let transparency: Int
            let layerDescription: String
            let colorSource: LayerColorSource
            let plotStyleName: String
            if version >= 23 {
                stateFlags = r.readUInt8()
                transparency = Layer.clampedTransparency(Int(r.readUInt8()))
                layerDescription = r.readString()
                let colorKind = r.readUInt8()
                let aciValue = Int(r.readInt32())
                let bookName = r.readString()
                switch colorKind {
                case 0 where (1...255).contains(aciValue):
                    colorSource = .aci(aciValue)
                case 2 where !bookName.isEmpty:
                    colorSource = .colorBook(name: bookName)
                default:
                    colorSource = .trueColor
                }
                plotStyleName = r.readString()
            } else {
                stateFlags = 0x08
                transparency = Layer.transparencyForOpacity(opacity)
                layerDescription = ""
                if DXFColorTable.isACI(resolvedColor) {
                    colorSource = .aci(Int(DXFColorTable.rgbaToACI(resolvedColor)))
                } else {
                    colorSource = .trueColor
                }
                plotStyleName = "Normal"
            }
            layers.append(Layer(handle: handle, name: name, isVisible: isVisible,
                                isFrozen: (stateFlags & 0x01) != 0,
                                freezeInNewViewports: (stateFlags & 0x02) != 0,
                                isLocked: (stateFlags & 0x04) != 0,
                                layerDescription: layerDescription,
                                isReconciled: (stateFlags & 0x08) != 0,
                                transparency: transparency,
                                lineWeight: lineWeight,
                                color: resolvedColor,
                                colorSource: colorSource,
                                lineType: lineType,
                                isPlottable: isPlottable,
                                plotStyleHandle: plotStyleHandle,
                                plotStyleName: plotStyleName))
        }
        return layers
    }

    // MARK: - Block Parsing

    private static func parseBlocks(_ r: BinaryReader, version: UInt32) throws -> [CADBlock] {
        let count = safeCount(r.readUInt32(), limit: maxSafeBlockCount, label: "blocks")
        var blocks: [CADBlock] = []
        for _ in 0..<count {
            let handle = r.readUUID()
            let name = r.readString()
            _ = r.readUInt32()  // pvaOffset
            _ = r.readUInt32()  // pvaByteCount
            _ = r.readUInt32()  // vertexCount
            _ = r.readUInt32()  // indexCount
            let bminX = Double(r.readFloat32())
            let bminY = Double(r.readFloat32())
            let bminZ = Double(r.readFloat32())
            let bmaxX = Double(r.readFloat32())
            let bmaxY = Double(r.readFloat32())
            let bmaxZ = Double(r.readFloat32())
            let bbox = BoundingBox3D(min: Vector3(x: bminX, y: bminY, z: bminZ),
                                      max: Vector3(x: bmaxX, y: bmaxY, z: bmaxZ))
            // Parse inline primitives (PVA is lossy, so we store originals too)
            let geometry = try parsePrimitives(r, version: version)
            let primitiveStyles = version >= 9 ? parsePrimitiveStyles(r) : [:]
            let dxfFlags = version >= 12 ? Int(r.readInt32()) : (name.hasPrefix("*") ? 1 : 0)
            let isInternalTableDisplayBlock = version >= 12
                ? r.readUInt8() != 0
                : name.uppercased().hasPrefix("*T")
            let primitiveXData = version >= 12 ? try parsePrimitiveXData(r) : [:]
            let attributeDefinitions = version >= 22
                ? try parseAttributeDefinitions(r, version: version) : []
            var block = CADBlock(handle: handle, name: name, geometry: geometry,
                                 primitiveStyles: primitiveStyles,
                                 primitiveXData: primitiveXData,
                                 dxfFlags: dxfFlags,
                                 isInternalTableDisplayBlock: isInternalTableDisplayBlock,
                                 attributeDefinitions: attributeDefinitions)
            block.localBoundingBox = bbox
            blocks.append(block)
        }
        return blocks
    }

    private static func parseAttributeDefinitions(
        _ r: BinaryReader, version: UInt32 = 23
    ) throws -> [CADAttributeDefinition] {
        let count = safeCount(r.readUInt32(), limit: maxSafeStyleCount, label: "attributeDefinitions")
        var defs: [CADAttributeDefinition] = []
        defs.reserveCapacity(count)
        for _ in 0..<count {
            let tag = r.readString()
            let prompt = r.readString()
            let defaultValue = r.readString()
            let position = Vector3(
                x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
            let height = r.readFloat64()
            let rotation = r.readFloat64()
            let styleRaw = r.readString()
            let alignH = Int(r.readInt32())
            let alignV = Int(r.readInt32())
            let flags = Int(r.readInt32())
            let generationFlags = version >= 24 ? Int(r.readInt32()) : 0
            let layerRaw = r.readString()
            defs.append(CADAttributeDefinition(
                tag: tag,
                prompt: prompt,
                defaultValue: defaultValue,
                position: position,
                height: height,
                rotation: rotation,
                style: styleRaw.isEmpty ? nil : styleRaw,
                alignH: alignH,
                alignV: alignV,
                flags: flags,
                generationFlags: generationFlags,
                layerName: layerRaw.isEmpty ? nil : layerRaw))
        }
        return defs
    }

    private static func parseAttributeValues(
        _ r: BinaryReader, version: UInt32 = 23
    ) throws -> [String: CADAttributeValue] {
        let count = safeCount(r.readUInt32(), limit: maxSafeStyleCount, label: "attributeValues")
        var values: [String: CADAttributeValue] = [:]
        values.reserveCapacity(count)
        for _ in 0..<count {
            let key = r.readString()
            let value = r.readString()
            let position: Vector3? = r.readUInt8() != 0
                ? Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                : nil
            let height: Double? = r.readUInt8() != 0 ? r.readFloat64() : nil
            let rotation: Double? = r.readUInt8() != 0 ? r.readFloat64() : nil
            let generationFlags: Int? = version >= 24 ? (r.readUInt8() != 0 ? Int(r.readInt32()) : nil) : nil
            values[key] = CADAttributeValue(
                value: value, position: position, height: height, rotation: rotation,
                generationFlags: generationFlags)
        }
        return values
    }

    private static func parsePrimitiveXData(
        _ r: BinaryReader
    ) throws -> [Int: [String: XDataValue]] {
        let count = safeCount(r.readUInt32(), limit: maxSafeStyleCount, label: "primitiveXData")
        var values: [Int: [String: XDataValue]] = [:]
        values.reserveCapacity(count)
        for _ in 0..<count {
            values[Int(r.readUInt32())] = try parseXDataDict(r)
        }
        return values
    }

    private static func parsePrimitiveStyles(_ r: BinaryReader) -> [Int: CADPrimitiveStyle] {
        let count = safeCount(r.readUInt32(), limit: maxSafeStyleCount, label: "primitiveStyles")
        var styles: [Int: CADPrimitiveStyle] = [:]
        styles.reserveCapacity(count)
        for _ in 0..<count {
            let index = Int(r.readUInt32())
            let flags = r.readUInt16()
            let layerName = (flags & (1 << 0)) != 0 ? r.readString() : nil
            let color: ColorRGBA?
            if (flags & (1 << 1)) != 0 {
                let value = r.readUInt32()
                color = ColorRGBA(
                    r: UInt8((value >> 24) & 0xFF),
                    g: UInt8((value >> 16) & 0xFF),
                    b: UInt8((value >> 8) & 0xFF),
                    a: UInt8(value & 0xFF))
            } else {
                color = nil
            }
            let lineType = (flags & (1 << 3)) != 0 ? r.readString() : nil
            let lineWeight = (flags & (1 << 5)) != 0 ? r.readFloat64() : nil
            let lineTypeScale = (flags & (1 << 7)) != 0 ? r.readFloat64() : nil
            let geomWidth = (flags & (1 << 8)) != 0 ? r.readFloat64() : nil
            let opacity = (flags & (1 << 9)) != 0 ? r.readFloat64() : nil
            let plotStyleHandle = (flags & (1 << 10)) != 0 ? r.readString() : nil
            let textBackgroundScale = (flags & (1 << 11)) != 0 ? r.readFloat64() : nil
            let textBackgroundColor: ColorRGBA?
            if (flags & (1 << 12)) != 0 {
                let value = r.readUInt32()
                textBackgroundColor = ColorRGBA(
                    r: UInt8((value >> 24) & 0xFF),
                    g: UInt8((value >> 16) & 0xFF),
                    b: UInt8((value >> 8) & 0xFF),
                    a: UInt8(value & 0xFF))
            } else {
                textBackgroundColor = nil
            }
            styles[index] = CADPrimitiveStyle(
                layerName: layerName,
                color: color,
                isColorByBlock: (flags & (1 << 2)) != 0,
                lineType: lineType,
                isLineTypeByBlock: (flags & (1 << 4)) != 0,
                lineWeight: lineWeight,
                isLineWeightByBlock: (flags & (1 << 6)) != 0,
                lineTypeScale: lineTypeScale,
                geomWidth: geomWidth,
                opacity: opacity,
                plotStyleHandle: plotStyleHandle,
                textBackgroundScale: textBackgroundScale,
                textBackgroundColor: textBackgroundColor,
                textBackgroundUsesViewportColor: (flags & (1 << 13)) != 0)
        }
        return styles
    }

    // MARK: - Entity Parsing

    private static func parseEntities(_ r: BinaryReader, version: UInt32) throws -> [CADEntity] {
        let count = safeCount(r.readUInt32(), limit: maxSafeEntityCount, label: "entities")
        var entities: [CADEntity] = []
        entities.reserveCapacity(count)
        for _ in 0..<count {
            let handle = r.readUUID()
            let layerID = r.readUUID()
            let blockIDUUID = r.readUUID()
            // nil blockID if all-zeros
            let blockID: UUID? = (blockIDUUID == UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))) ? nil : blockIDUUID
            let transform = try readTransform(r)
            let flags = r.readUInt8()
            let hasXData = (flags & 0x01) != 0
            let hasLocalGeom = (flags & 0x02) != 0
            let hasDrawOrder = (flags & 0x04) != 0
            let hasDimensionMetadata = (flags & 0x08) != 0
            let hasArrayData = version >= 14 && (flags & 0x10) != 0
            let hasLeaderData = version >= 15 && (flags & 0x20) != 0
            let hasAttributeValues = version >= 22 && (flags & 0x40) != 0

            // bbox
            let bminX = Double(r.readFloat32())
            let bminY = Double(r.readFloat32())
            let bminZ = Double(r.readFloat32())
            let bmaxX = Double(r.readFloat32())
            let bmaxY = Double(r.readFloat32())
            let bmaxZ = Double(r.readFloat32())
            let bbox = BoundingBox3D(min: Vector3(x: bminX, y: bminY, z: bminZ),
                                      max: Vector3(x: bmaxX, y: bmaxY, z: bmaxZ))
            let isEmptyBBox = bminX == 0 && bminY == 0 && bminZ == 0
                            && bmaxX == 0 && bmaxY == 0 && bmaxZ == 0

            // local geometry PVA ref
            _ = hasLocalGeom ? r.readUInt32() : 0  // pvaOffset
            _ = hasLocalGeom ? r.readUInt32() : 0  // pvaByteCount
            _ = hasLocalGeom ? r.readUInt32() : 0  // vertexCount

            // local geometry primitives (serialized after PVA refs for round-tripping)
            let localGeom: [CADPrimitive]? = hasLocalGeom ? try parsePrimitives(r, version: version) : nil

            // xdata
            var xdata: [String: XDataValue] = [:]
            if hasXData {
                xdata = try parseXDataDict(r)
            }

            // drawOrder (v6+, flag 0x04)
            var drawOrder: Int = Int.max
            if hasDrawOrder {
                let raw = r.readInt32()
                drawOrder = raw == Int32.max ? Int.max : Int(raw)
            } else if version <= 5 {
                // Backward compat: migrate from legacy xdata key
                if case .int(let v) = xdata["dxf.drawOrder"] {
                    drawOrder = v
                    xdata.removeValue(forKey: "dxf.drawOrder")
                }
            }
            
            var dimensionMetadataBox: CADDimensionMetadataBox? = nil
            if hasDimensionMetadata {
                dimensionMetadataBox = try parseDimensionMetadata(r)
            }
            var arrayData: CADArrayData? = nil
            if hasArrayData {
                let byteCount = safeCount(r.readUInt32(), limit: 16 * 1024 * 1024, label: "arrayData")
                let bytes = r.readBytes(count: byteCount)
                arrayData = try? JSONDecoder().decode(CADArrayData.self, from: bytes)
            }

            var leaderData: CADLeaderDataBox? = nil
            if hasLeaderData {
                let byteCount = safeCount(r.readUInt32(), limit: 16 * 1024 * 1024, label: "leaderData")
                let bytes = r.readBytes(count: byteCount)
                if let decoded = try? JSONDecoder().decode(CADLeaderData.self, from: bytes) {
                    leaderData = CADLeaderDataBox(decoded)
                }
            }

            var attributeValues: [String: CADAttributeValue] = [:]
            if hasAttributeValues {
                attributeValues = try parseAttributeValues(r, version: version)
            }

            var entity = CADEntity(
                handle: handle, layerID: layerID, blockID: blockID,
                localGeometry: localGeom, dimensionMetadata: dimensionMetadataBox,
                leaderData: leaderData,
                arrayData: arrayData,
                transform: transform, xdata: xdata,
                attributeValues: attributeValues,
                drawOrder: drawOrder,
                localBoundingBox: isEmptyBBox ? nil : bbox
            )
            // If entity has a blockID but no local bbox, it'll get set when added to document
            if !isEmptyBBox {
                entity.updateAnchorCache()
            }
            entities.append(entity)
        }
        return entities
    }



    private static func parseDimensionMetadata(_ r: BinaryReader) throws -> CADDimensionMetadataBox {
        let styleLen = Int(r.readUInt32())
        let styleBytes = r.readBytes(count: styleLen)
        let styleName = String(decoding: styleBytes, as: UTF8.self)
        
        let typeRaw = Int(r.readInt32())
        let type = CADDimensionType(rawValue: typeRaw) ?? .linearOrRotated
        
        let measurement = r.readFloat64()
        let p1 = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
        let p2 = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
        
        let hasP3 = r.readUInt8() != 0
        let p3: Vector3? = hasP3 ? Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()) : nil
        
        let tp = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
        
        let overrideLen = Int(r.readUInt32())
        var textOverride: String? = nil
        if overrideLen > 0 {
            let ovBytes = r.readBytes(count: overrideLen)
            textOverride = String(decoding: ovBytes, as: UTF8.self)
        }
        
        let rot = r.readFloat64()
        let flags = Int(r.readInt32())
        
        let metadata = CADDimensionMetadata(
            styleName: styleName,
            type: type,
            measurement: measurement,
            defPoint: p1,
            defPoint2: p2,
            defPoint3: p3,
            textMidpoint: tp,
            textOverride: textOverride,
            rotationAngle: rot,
            flags: flags
        )
        return CADDimensionMetadataBox(metadata)
    }

    // MARK: - Constraint Parsing

    private static func parseConstraints(_ r: BinaryReader) throws -> [CADConstraint] {
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "constraints")
        var constraints: [CADConstraint] = []
        for _ in 0..<count {
            let handle = r.readUUID()
            guard let cType = ConstraintType(rawValue: r.readUInt8()) else {
                throw EABError.corruptedSectionTable
            }
            let entityA = r.readUUID()
            let entityBUUID = r.readUUID()
            let entityB: UUID? = (entityBUUID == UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))) ? nil : entityBUUID
            // Field order matches the writer (and CADConstraint
            // declaration order): subA, idxA, subB, idxB.
            guard let subA = ConstraintSubEntity(rawValue: r.readUInt8()) else {
                throw EABError.corruptedSectionTable
            }
            let subIdxA = r.readUInt8()
            guard let subB = ConstraintSubEntity(rawValue: r.readUInt8()) else {
                throw EABError.corruptedSectionTable
            }
            let subIdxB = r.readUInt8()
            let paramCount = Int(r.readUInt8())
            var params: [Double] = []
            for _ in 0..<paramCount { params.append(r.readFloat64()) }
            let flags = r.readUInt8()
            let isEnabled = (flags & 0x01) != 0
            let isDriven = (flags & 0x02) != 0

            constraints.append(CADConstraint(
                handle: handle, type: cType, entityA: entityA, entityB: entityB,
                subEntityA: subA, subIndexA: subIdxA,
                subEntityB: subB, subIndexB: subIdxB,
                params: params, isEnabled: isEnabled, isDriven: isDriven))
        }
        return constraints
    }

    // MARK: - Solved Transforms Parsing

    private static func parseSolvedTransforms(_ r: BinaryReader) throws -> [UUID: Transform3D] {
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "solvedTransforms")
        var transforms: [UUID: Transform3D] = [:]
        for _ in 0..<count {
            let handle = r.readUUID()
            let transform = try readTransform(r)
            _ = r.readFloat32(); _ = r.readFloat32(); _ = r.readFloat32()  // bbox min
            _ = r.readFloat32(); _ = r.readFloat32(); _ = r.readFloat32()  // bbox max
            transforms[handle] = transform
        }
        return transforms
    }

    // MARK: - Transform Read

    private static func readTransform(_ r: BinaryReader) throws -> Transform3D {
        // Read 16 f64 values (row-major)
        var raw: [Double] = []
        for _ in 0..<16 { raw.append(r.readFloat64()) }
        return Transform3D(raw: raw)
    }

    // MARK: - XData Dict Parsing

    private static func parseXDataDict(_ r: BinaryReader) throws -> [String: XDataValue] {
        let count = Int(r.readUInt16())
        var dict: [String: XDataValue] = [:]
        dict.reserveCapacity(count)
        for _ in 0..<count {
            let keyLen = Int(r.readUInt8())
            let keyBytes = r.readBytes(count: keyLen)
            guard let key = String(data: keyBytes, encoding: .utf8) else { continue }
            let type = r.readUInt8()
            switch type {
            case 0:  // string
                dict[key] = .string(r.readString())
            case 1:  // double
                dict[key] = .double(r.readFloat64())
            case 2:  // int
                dict[key] = .int(Int(r.readUInt64()))
            case 3:  // bool
                dict[key] = .bool(r.readUInt8() != 0)
            case 4:  // date
                dict[key] = .date(Date(timeIntervalSince1970: r.readFloat64()))
            default:
                break
            }
        }
        return dict
    }

    // MARK: - Text Style Fonts Parsing

    private static func parseTextStyles(_ r: BinaryReader, version: UInt32) throws -> [String: CADTextStyle] {
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "textStyles")
        var styles: [String: CADTextStyle] = ["Standard": .standard]
        styles.reserveCapacity(count + 1)
        for _ in 0..<count {
            let styleName = r.readString()
            let fontFile = r.readString()
            let style: CADTextStyle
            if version >= 13 {
                style = CADTextStyle(
                    name: styleName,
                    fontFile: fontFile,
                    fixedHeight: r.readFloat64(),
                    widthFactor: r.readFloat64(),
                    obliqueAngle: r.readFloat64(),
                    isAnnotative: r.readUInt8() != 0
                ).normalized
            } else {
                style = CADTextStyle(name: styleName, fontFile: fontFile).normalized
            }
            if !style.name.isEmpty { styles[style.name] = style }
        }
        return styles
    }

    // MARK: - Linetype Patterns Parsing

    private static func parseLinetypePatterns(_ r: BinaryReader) throws -> [String: [Double]] {
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "linetypePatterns")
        var patterns: [String: [Double]] = [:]
        patterns.reserveCapacity(count)
        for _ in 0..<count {
            let name = r.readString()
            let patternCount = safeCount(r.readUInt32(), limit: 10_000, label: "patternDashes")
            var pattern: [Double] = []
            pattern.reserveCapacity(patternCount)
            for _ in 0..<patternCount {
                pattern.append(r.readFloat64())
            }
            patterns[name] = pattern
        }
        return patterns
    }

    // MARK: - Image Store Parsing

    private static func parseImageStore(_ r: BinaryReader) throws -> [String: CADImageAsset] {
        let count = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "imageStore")
        var store: [String: CADImageAsset] = [:]
        store.reserveCapacity(count)
        for _ in 0..<count {
            let name = r.readString()
            let originalFilename = r.readString()
            let mimeType = r.readString()
            let pixelWidth = safeCount(r.readUInt32(), limit: 100_000, label: "imgPixelWidth")
            let pixelHeight = safeCount(r.readUInt32(), limit: 100_000, label: "imgPixelHeight")
            let sha256 = r.readString()
            let rawDataLen = r.readUInt64()
            guard rawDataLen <= UInt64(Int.max) else {
                throw EABError.readError("Image asset '\(name)' data length overflow")
            }
            let dataLen = Int(rawDataLen)
            // Safety: cap max data length to avoid OOM on corrupt files
            guard dataLen <= CADImageAsset.maxFileBytes else {
                throw EABError.readError("Image asset '\(name)' exceeds max file size")
            }
            let data = r.readBytes(count: dataLen)
            let asset = CADImageAsset(
                name: name,
                originalFilename: originalFilename,
                mimeType: mimeType,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                sha256: sha256,
                data: data
            )
            store[name] = asset
        }
        return store
    }

    // MARK: - Metadata Parsing

    private struct MetadataPayload {
        let activeLayerID: UUID?
        let autoContrastTrueColor: Bool
        let globalLineTypeScale: Double
        let insertionBase: Vector3
        /// $PSLTSCALE tail byte (EAB custom count >= 34); older files default 1.
        let paperSpaceLinetypeScale: Int
    }

    /// Reads activeLayerID, autoContrastTrueColor, and globalLineTypeScale from the metadata section.
    /// The metadata format is: createdAt(f64), modifiedAt(f64), author(string),
    /// appNameLen(u16)+appName(bytes), version(u32×3), constraintTimestamp(f64),
    /// activeLayerID(uuid), customByteCount(u32) [autoContrastTrueColor(u8) + globalLineTypeScale(f64)].
    private static func parseMetadataPayload(_ r: BinaryReader) throws -> MetadataPayload {
        _ = r.readFloat64()  // createdAt
        _ = r.readFloat64()  // modifiedAt
        _ = r.readString()   // author
        let appNameLen = Int(r.readUInt16())
        _ = r.readBytes(count: appNameLen)  // appName
        _ = r.readUInt32(); _ = r.readUInt32(); _ = r.readUInt32()  // version
        _ = r.readFloat64()  // constraintTimestamp
        let layerID = r.readUUID()
        let allZeros = UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))
        let activeID = layerID == allZeros ? nil : layerID

        var autoContrastTrueColor = true
        var globalLineTypeScale = 1.0
        var paperSpaceLinetypeScale = 1
        var insertionBase: Vector3 = .zero

        if r.remaining >= 4 {
            let customByteCount = r.readUInt32()
            if customByteCount >= 9 && r.remaining >= 9 {
                autoContrastTrueColor = r.readUInt8() != 0
                globalLineTypeScale = r.readFloat64()
                var consumed: UInt32 = 9
                // Insertion base (3×f64) appended after the v4 bytes.
                // Older files stop at 9; newer unknown tails are skipped.
                if customByteCount >= 33 && r.remaining >= 24 {
                    insertionBase = Vector3(
                        x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                    consumed = 33
                }
                // PSLTSCALE tail byte appended after the insertion base.
                if customByteCount >= 34 && r.remaining >= 1 {
                    let raw = r.readUInt8()
                    paperSpaceLinetypeScale = raw == 0 ? 0 : 1
                    consumed = 34
                }
                if customByteCount > consumed
                    && r.remaining >= Int(customByteCount - consumed) {
                    _ = r.readBytes(count: Int(customByteCount - consumed))
                }
            } else if customByteCount > 0 && r.remaining >= Int(customByteCount) {
                _ = r.readBytes(count: Int(customByteCount))
            }
        }

        return MetadataPayload(
            activeLayerID: activeID,
            autoContrastTrueColor: autoContrastTrueColor,
            globalLineTypeScale: globalLineTypeScale,
            insertionBase: insertionBase,
            paperSpaceLinetypeScale: paperSpaceLinetypeScale
        )
    }

    // MARK: - BVH Tree Parsing

    private static func parseBVHTree(_ r: BinaryReader) throws -> BVHTree {
        // Entity indices
        let entityCount = safeCount(r.readUInt32(), limit: maxSafeEntityCount, label: "bvhEntities")
        var entityIndices: [UInt32] = []
        for _ in 0..<entityCount { entityIndices.append(r.readUInt32()) }

        // Block indices
        let blockCount = safeCount(r.readUInt32(), limit: maxSafeBlockCount, label: "bvhBlocks")
        var blockIndices: [UInt32] = []
        for _ in 0..<blockCount { blockIndices.append(r.readUInt32()) }

        // Nodes
        let nodeCount = safeCount(r.readUInt32(), limit: maxSafeSectionCount, label: "bvhNodes")
        var nodes: [BVHNode] = []
        nodes.reserveCapacity(nodeCount)
        for _ in 0..<nodeCount {
            let flags = r.readUInt8()
            let splitAxis = r.readUInt8()
            let childCount = r.readUInt8()
            _ = r.readUInt8()  // alignment pad
            let firstPrim = r.readUInt32()
            let primCount = r.readUInt32()
            let bminX = r.readFloat32(); let bminY = r.readFloat32(); let bminZ = r.readFloat32()
            let bmaxX = r.readFloat32(); let bmaxY = r.readFloat32(); let bmaxZ = r.readFloat32()
            nodes.append(BVHNode(
                isLeaf: (flags & 0x01) != 0,
                splitAxis: splitAxis, childCount: childCount,
                firstPrimitive: firstPrim, primitiveCount: primCount,
                bboxMin: (bminX, bminY, bminZ),
                bboxMax: (bmaxX, bmaxY, bmaxZ)))
        }
        return BVHTree(nodes: nodes, entityIndices: entityIndices, blockIndices: blockIndices)
    }

    // MARK: - CADPrimitive Parsing

    /// Parse CADPrimitives from inline block/entity record data.
    private static func parsePrimitives(_ r: BinaryReader, version: UInt32) throws -> [CADPrimitive] {
        let count = safeCount(r.readUInt32(), limit: maxSafePrimitiveCount, label: "primitives")
        guard count > 0 else { return [] }
        var prims: [CADPrimitive] = []
        prims.reserveCapacity(count)
        for _ in 0..<count {
            let type = r.readUInt8()
            let readColor = { () -> ColorRGBA? in
                guard version >= 2 else { return nil }
                let hasColor = r.readUInt8()
                if hasColor != 0 {
                    return ColorRGBA(r: r.readUInt8(), g: r.readUInt8(), b: r.readUInt8(), a: r.readUInt8())
                }
                return nil
            }
            let readHatchPathMetadata = { () -> (edges: [CADHatchEdge], carrier: Bool, loopType: Int?, sourceHandles: [UInt32]) in
                guard version >= 11 else { return ([], false, nil, []) }
                let carrier = r.readUInt8() != 0
                let loopType: Int?
                if version >= 12 {
                    let raw = Int(r.readInt32())
                    loopType = raw >= 0 ? raw : nil
                } else {
                    loopType = nil
                }
                var sourceHandles: [UInt32] = []
                if version >= 16 {
                    let handleCount = safeCount(r.readUInt32(), limit: maxSafeHatchEdgeCount, label: "hatchSourceHandles")
                    sourceHandles.reserveCapacity(handleCount)
                    for _ in 0..<handleCount { sourceHandles.append(r.readUInt32()) }
                }
                let edgeCount = safeCount(r.readUInt32(), limit: maxSafeHatchEdgeCount, label: "hatchEdges")
                var edges: [CADHatchEdge] = []
                edges.reserveCapacity(edgeCount)
                for _ in 0..<edgeCount {
                    switch r.readUInt8() {
                    case 0:
                        let start = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                        let end = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                        edges.append(.line(start: start, end: end))
                    case 1:
                        let center = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                        edges.append(.circularArc(center: center,
                                                  radius: r.readFloat64(),
                                                  startAngle: r.readFloat64(),
                                                  sweep: r.readFloat64()))
                    case 2:
                        let center = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                        let axisU = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                        let axisV = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                        edges.append(.ellipticalArc(center: center, axisU: axisU, axisV: axisV,
                                                    startParam: r.readFloat64(), sweep: r.readFloat64()))
                    case 3:
                        let degree = Int(r.readUInt32())
                        let closed = r.readUInt8() != 0
                        let periodic = r.readUInt8() != 0
                        let controlCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "splineCtrlPts")
                        var controlPoints: [Vector3] = []
                        controlPoints.reserveCapacity(controlCount)
                        for _ in 0..<controlCount {
                            controlPoints.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                        }
                        let knotCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "splineKnots")
                        var knots: [Double] = []
                        knots.reserveCapacity(knotCount)
                        for _ in 0..<knotCount { knots.append(r.readFloat64()) }
                        let hasWeights = r.readUInt8() != 0
                        var weights: [Double]? = nil
                        if hasWeights {
                            let weightCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "splineWeights")
                            var values: [Double] = []
                            values.reserveCapacity(weightCount)
                            for _ in 0..<weightCount { values.append(r.readFloat64()) }
                            weights = values
                        }
                        edges.append(.spline(CADHatchSplineData(
                            controlPoints: controlPoints,
                            knots: knots,
                            degree: degree,
                            weights: weights,
                            closed: closed,
                            periodic: periodic)))
                    case 4:
                        let degree = Int(r.readUInt32())
                        let closed = r.readUInt8() != 0
                        let periodic = r.readUInt8() != 0
                        let rational = r.readUInt8() != 0
                        let controlCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "hatchSplineCtrlPts")
                        var controlPoints: [Vector3] = []
                        controlPoints.reserveCapacity(controlCount)
                        for _ in 0..<controlCount {
                            controlPoints.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                        }
                        let knotCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "hatchSplineKnots")
                        var knots: [Double] = []
                        knots.reserveCapacity(knotCount)
                        for _ in 0..<knotCount { knots.append(r.readFloat64()) }
                        let hasWeights = r.readUInt8() != 0
                        var weights: [Double]? = nil
                        if hasWeights {
                            let weightCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "hatchSplineWeights")
                            var values: [Double] = []
                            values.reserveCapacity(weightCount)
                            for _ in 0..<weightCount { values.append(r.readFloat64()) }
                            weights = values
                        }
                        let fitCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "hatchSplineFitPts")
                        var fitPoints: [Vector3] = []
                        fitPoints.reserveCapacity(fitCount)
                        for _ in 0..<fitCount {
                            fitPoints.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                        }
                        let startTangent: Vector3? = r.readUInt8() != 0
                            ? Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                            : nil
                        let endTangent: Vector3? = r.readUInt8() != 0
                            ? Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                            : nil
                        edges.append(.spline(CADHatchSplineData(
                            controlPoints: controlPoints,
                            knots: knots,
                            degree: degree,
                            weights: weights,
                            fitPoints: fitPoints,
                            startTangent: startTangent,
                            endTangent: endTangent,
                            closed: closed,
                            periodic: periodic,
                            rational: rational)))
                    default:
                        break
                    }
                }
                return (edges, carrier, loopType, sourceHandles)
            }
            switch type {
            case 0: // point
                let pos = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let color = readColor()
                prims.append(.point(position: pos, color: color))
            case 1: // line
                let start = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let end   = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let color = readColor()
                prims.append(.line(start: start, end: end, color: color))
            case 2: // rect
                let origin = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let size   = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: 0)
                let color = readColor()
                prims.append(.rect(origin: origin, size: size, color: color))
            case 3: // fillRect
                let origin = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let size   = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: 0)
                let color = readColor()
                prims.append(.fillRect(origin: origin, size: size, color: color))
            case 4: // polygon
                let ptCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "polygonVerts")
                var pts: [Vector3] = []
                for _ in 0..<ptCount {
                    pts.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                }
                let color = readColor()
                prims.append(.polygon(points: pts, color: color))
            case 15: // polyline
                let ptCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "polylineVerts")
                var pts: [Vector3] = []
                for _ in 0..<ptCount {
                    pts.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                }
                let color = readColor()
                prims.append(.polyline(points: pts, color: color))
            case 18: // bulge-aware polyline
                let isClosed = r.readUInt8() != 0
                let lineTypeGenerationEnabled = r.readUInt8() != 0
                // EAB v25: PEDIT curve state (see EABVersion).
                let curveTypeRaw: UInt8 = version >= 25 ? r.readUInt8() : 0
                let curveType = CADPolylineCurveType(rawValue: curveTypeRaw) ?? .none
                let vertexCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "bulgePolyVerts")
                var vertices: [CADPolylineVertex] = []
                vertices.reserveCapacity(vertexCount)
                for _ in 0..<vertexCount {
                    let position = Vector3(
                        x: r.readFloat64(),
                        y: r.readFloat64(),
                        z: r.readFloat64())
                    let bulge = r.readFloat64()
                    let startWidth = r.readFloat64()
                    let endWidth = r.readFloat64()
                    var kind = CADPolylineVertexKind.normal
                    var tangent: Double? = nil
                    if version >= 25 {
                        kind = CADPolylineVertexKind(rawValue: r.readUInt8()) ?? .normal
                        if r.readUInt8() != 0 { tangent = r.readFloat64() }
                    }
                    vertices.append(CADPolylineVertex(
                        position: position,
                        bulge: bulge,
                        startWidth: startWidth,
                        endWidth: endWidth,
                        kind: kind,
                        tangent: tangent))
                }
                let metadata = readHatchPathMetadata()
                let color = readColor()
                prims.append(.polyline(
                    path: CADPolyline(
                        vertices: vertices,
                        isClosed: isClosed,
                        lineTypeGenerationEnabled: lineTypeGenerationEnabled,
                        curveType: curveType,
                        hatchEdges: metadata.edges,
                        isHatchBoundaryCarrier: metadata.carrier,
                        hatchLoopType: metadata.loopType,
                        hatchSourceBoundaryHandles: metadata.sourceHandles),
                    color: color))
            case 7: // fillPolygon
                let ptCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "fillPolyVerts")
                var pts: [Vector3] = []
                for _ in 0..<ptCount {
                    pts.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                }
                let color = readColor()
                prims.append(.fillPolygon(points: pts, color: color))
            case 5: // circle
                let center = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let radius = r.readFloat64()
                let color = readColor()
                prims.append(.circle(center: center, radius: radius, color: color))
            case 6: // arc
                let center = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let radius = r.readFloat64()
                let startAngle = r.readFloat64()
                let endAngle = r.readFloat64()
                let color = readColor()
                prims.append(.arc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, color: color))
            case 8: // text
                let pos = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let text = r.readString()
                let height = r.readFloat64()
                let rotation = r.readFloat64()
                let styleStr = r.readString()
                let style = styleStr.isEmpty ? nil : styleStr
                let alignH = Int(r.readUInt32())
                let alignV = Int(r.readUInt32())
                let mtextWidthVal = r.readFloat64()
                let mtextWidth = mtextWidthVal < 0 ? nil : mtextWidthVal
                let color = readColor()
                prims.append(.text(
                    position: pos,
                    text: text,
                    height: height,
                    rotation: rotation,
                    style: style,
                    alignH: alignH,
                    alignV: alignV,
                    mtextWidth: mtextWidth,
                    color: color
                ))
            case 11: // spline
                let cpCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "splineCPs")
                var controlPoints: [Vector3] = []
                for _ in 0..<cpCount {
                    controlPoints.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                }
                let knotCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "splineKnots2")
                var knots: [Double] = []
                for _ in 0..<knotCount {
                    knots.append(r.readFloat64())
                }
                let degree = Int(r.readUInt32())
                let hasWeights = r.readUInt8() != 0
                var weights: [Double]? = nil
                if hasWeights {
                    var w: [Double] = []
                    for _ in 0..<cpCount {
                        w.append(r.readFloat64())
                    }
                    weights = w
                }
                let color = readColor()
                prims.append(.spline(controlPoints: controlPoints, knots: knots,
                                     degree: degree, weights: weights, color: color))
            case 20: // penStroke
                let vertexCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "penStrokeVerts")
                var vertices: [PenStrokeVertex] = []
                for _ in 0..<vertexCount {
                    let pos = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                    let pressure = r.readFloat64()
                    let xtilt = r.readFloat64()
                    let ytilt = r.readFloat64()
                    let rotation = r.readFloat64()
                    vertices.append(PenStrokeVertex(position: pos, pressure: pressure, xtilt: xtilt, ytilt: ytilt, rotation: rotation))
                }
                let baseLineWeight = r.readFloat64()
                let color = readColor()
                prims.append(.penStroke(vertices: vertices, baseLineWeight: baseLineWeight, color: color))
            case 12: // ellipse
                let center = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let majorAxis = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let minorRatio = r.readFloat64()
                let color = readColor()
                prims.append(.ellipse(center: center, majorAxis: majorAxis, minorRatio: minorRatio, color: color))
            case 13: // hatch
                let bCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "hatchBoundary")
                var boundary: [Vector3] = []
                for _ in 0..<bCount {
                    boundary.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                }
                let pattern = r.readString()
                let scale = r.readFloat64()
                let angle = r.readFloat64()
                let color = readColor()
                prims.append(.hatch(boundary: boundary, pattern: pattern, scale: scale, angle: angle, color: color, backgroundColor: nil))
            case 19: // hatchPath
                func readPath() -> CADPolyline {
                    let count = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "hatchPathVerts")
                    let isClosed = r.readUInt8() != 0
                    let lineTypeGenerationEnabled = r.readUInt8() != 0
                    var vertices: [CADPolylineVertex] = []
                    vertices.reserveCapacity(count)
                    for _ in 0..<count {
                        let position = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                        let bulge = r.readFloat64()
                        let startWidth = r.readFloat64()
                        let endWidth = r.readFloat64()
                        vertices.append(CADPolylineVertex(
                            position: position,
                            bulge: bulge,
                            startWidth: startWidth,
                            endWidth: endWidth))
                    }
                    let metadata = readHatchPathMetadata()
                    return CADPolyline(vertices: vertices,
                                       isClosed: isClosed,
                                       lineTypeGenerationEnabled: lineTypeGenerationEnabled,
                                       hatchEdges: metadata.edges,
                                       isHatchBoundaryCarrier: metadata.carrier,
                                       hatchLoopType: metadata.loopType,
                                       hatchSourceBoundaryHandles: metadata.sourceHandles)
                }
                let boundary = readPath()
                let holeCount = safeCount(r.readUInt32(), limit: maxSafeHatchEdgeCount, label: "hatchHoles")
                var holes: [CADPolyline] = []
                holes.reserveCapacity(holeCount)
                for _ in 0..<holeCount { holes.append(readPath()) }
                let pattern = r.readString()
                let scale = r.readFloat64()
                let angle = r.readFloat64()
                let color = readColor()
                let backgroundColor = readColor()
                prims.append(.hatchPath(boundary: boundary, holes: holes, pattern: pattern, scale: scale, angle: angle, color: color, backgroundColor: backgroundColor))

            case 14: // ray
                let start = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let direction = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let color = readColor()
                prims.append(.ray(start: start, direction: direction, color: color))
            case 21: // xline
                let point = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let direction = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let color = readColor()
                prims.append(.xline(point: point, direction: direction, color: color))
            case 16: // image
                let insertion = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let uAxis = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let vAxis = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let imageName = r.readString()
                let clipCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "imageClip")
                let clipBoundary: [Vector3]? = clipCount > 0 ? (0..<clipCount).map { _ in
                    Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                } : nil
                let hasTint = r.readUInt8()
                let tint: ColorRGBA? = hasTint != 0
                    ? ColorRGBA(r: r.readUInt8(), g: r.readUInt8(), b: r.readUInt8(), a: r.readUInt8())
                    : nil
                prims.append(.image(
                    insertion: insertion,
                    uAxis: uAxis,
                    vAxis: vAxis,
                    imageName: imageName,
                    clipBoundary: clipBoundary,
                    tint: tint
                ))
            case 9: // fillComplexPolygon
                let outerCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "fillComplexOuter")
                var outer: [Vector3] = []
                for _ in 0..<outerCount {
                    outer.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                }
                let holeCount = safeCount(r.readUInt32(), limit: maxSafeHatchEdgeCount, label: "fillComplexHoles")
                var holes: [[Vector3]] = []
                for _ in 0..<holeCount {
                    let hc = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "fillComplexHoleVerts")
                    var hole: [Vector3] = []
                    for _ in 0..<hc {
                        hole.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                    }
                    holes.append(hole)
                }
                let color = readColor()
                prims.append(.fillComplexPolygon(outer: outer, holes: holes, color: color))
            case 17: // table
                let origin = Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64())
                let jsonStr = r.readString()
                let data: DataTableData
                if let jsonData = jsonStr.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(DataTableData.self, from: jsonData) {
                    data = decoded
                } else {
                    data = DataTableData()
                }
                let hasColor = r.readUInt8()
                let color: ColorRGBA? = hasColor != 0
                    ? ColorRGBA(r: r.readUInt8(), g: r.readUInt8(), b: r.readUInt8(), a: r.readUInt8())
                    : nil
                prims.append(.table(data: data, origin: origin, color: color))
            case 10: // gradient
                let outerCount = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "gradientOuter")
                var outer: [Vector3] = []
                for _ in 0..<outerCount {
                    outer.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                }
                let holeCount = safeCount(r.readUInt32(), limit: maxSafeHatchEdgeCount, label: "gradientHoles")
                var holes: [[Vector3]] = []
                for _ in 0..<holeCount {
                    let hc = safeCount(r.readUInt32(), limit: maxSafeVertexCount, label: "gradientHoleVerts")
                    var hole: [Vector3] = []
                    for _ in 0..<hc {
                        hole.append(Vector3(x: r.readFloat64(), y: r.readFloat64(), z: r.readFloat64()))
                    }
                    holes.append(hole)
                }
                let gradientName = r.readString()
                let gradientAngle = r.readFloat64()
                let color1 = readColor() ?? .white
                let color2 = readColor() ?? .white
                prims.append(.gradient(outer: outer, holes: holes,
                                       gradientName: gradientName, angle: gradientAngle,
                                       color1: color1, color2: color2))
            default:
                throw EABError.readError("Unknown primitive type: \(type)")
            }
        }
        return prims
    }
}
